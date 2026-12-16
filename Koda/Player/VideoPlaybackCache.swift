import AVFoundation
import Foundation
import Observation

/// A bounded cache of the videos watched, stored as AVFoundation offline HLS packages. While a
/// video streams, a capped-quality copy is downloaded in the background; when the connection drops
/// the player can continue from the package, and a later play starts from it directly. The cache
/// has a size limit, evicts the oldest videos, and can be cleared in Settings.
@MainActor
@Observable
final class VideoPlaybackCache: NSObject {
    nonisolated struct Entry: Codable, Hashable, Identifiable, Sendable {
        var id: String
        var title: String
        var relativePath: String
        var bytes: Int64
        var date: Date
    }

    static let shared = VideoPlaybackCache()
    static let enabledKey = "videoPlaybackCache"
    static let limitKey = "videoPlaybackCacheMB"
    static let defaultLimitMB = 2048
    static let limitsMB = [512, 1024, 2048, 4096, 8192]
    nonisolated static let sessionIdentifier = "com.koda.video-playback-cache"

    private(set) var entries: [String: Entry] = [:]
    /// Called once a background session has delivered its events.
    @ObservationIgnored var backgroundCompletion: (() -> Void)?
    @ObservationIgnored private var session: AVAssetDownloadURLSession!
    @ObservationIgnored private var delegate: Delegate!
    @ObservationIgnored private var tasks: [String: AVAssetDownloadTask] = [:]
    @ObservationIgnored private var locations: [String: URL] = [:]
    @ObservationIgnored private var taskTokens: [String: UUID] = [:]
    @ObservationIgnored private var titles: [String: String] = [:]
    /// Videos removed (or cleared) while their copy was still downloading: their late completion
    /// must not bring the entry back.
    @ObservationIgnored private var removedIds: Set<String> = []
    /// video-playback-cache.json is there but couldn't be read (locked: launched before the first
    /// unlock after a reboot). Saving would forget every cached video; read again once it opens.
    @ObservationIgnored private var isWaitingForFile = false

    var isEnabled: Bool { UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true }
    var limitMB: Int {
        if let stored = UserDefaults.standard.object(forKey: Self.limitKey) as? Int { return max(0, stored) }
        return Self.defaultLimitMB
    }
    var limitBytes: Int64 { Int64(limitMB) * 1024 * 1024 }
    var totalBytes: Int64 { entries.values.reduce(0) { $0 + $1.bytes } }
    var sortedEntries: [Entry] { entries.values.sorted { $0.date > $1.date } }

    private nonisolated static var metadataURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("video-playback-cache.json")
    }

    override init() {
        super.init()
        delegate = Delegate(manager: self)
        // A foreground session: the cache is a playback aid, not a user download, and the package
        // is complete by the time it is recorded.
        let config = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        config.timeoutIntervalForRequest = 30
        session = AVAssetDownloadURLSession(configuration: config, assetDownloadDelegate: delegate, delegateQueue: .main)
        switch ProtectedFile.read(Self.metadataURL) {
        case .missing: break
        case .locked: isWaitingForFile = true
        case .data(let data):
            if let decoded = try? JSONDecoder().decode([String: Entry].self, from: data) { entries = decoded }
        }
        ProtectedDataRetry.observe { [weak self] in self?.retryLockedLoad() }
        if !isWaitingForFile { tidy() }
    }

    /// Forgets entries whose package is gone, and keeps the cache under its limit.
    private func tidy(saving: Bool = false) {
        let present = entries.filter { localURL(for: $0.key) != nil }
        // Unchanged (every launch, usually): no rewrite of the file on the main thread.
        if saving || present.count != entries.count {
            entries = present
            save()
        }
        trim(protectedID: VideoPlayerModel.shared.current?.id)
    }

    /// Reads the file that was locked at launch; videos cached meanwhile keep their newer entries.
    func retryLockedLoad() {
        guard isWaitingForFile else { return }
        let read = ProtectedFile.read(Self.metadataURL)
        guard read != .locked else { return }
        isWaitingForFile = false
        var stored: [String: Entry] = [:]
        if case .data(let data) = read { stored = (try? JSONDecoder().decode([String: Entry].self, from: data)) ?? [:] }
        entries = stored.filter { !removedIds.contains($0.key) }.merging(entries) { _, newer in newer }
        tidy(saving: true)
    }

    // MARK: Paths

    nonisolated static func absolute(_ relativePath: String) -> URL {
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(relativePath)
    }

    /// The cached package paths, read without starting the download session: the video-download
    /// manager consults this before it sweeps orphaned packages.
    nonisolated static func storedRelativePaths() -> Set<String> {
        guard let data = try? Data(contentsOf: metadataURL),
              let decoded = try? JSONDecoder().decode([String: Entry].self, from: data) else { return [] }
        return Set(decoded.values.map(\.relativePath))
    }

    func localURL(for id: String) -> URL? {
        guard let entry = entries[id] else { return nil }
        let url = Self.absolute(entry.relativePath)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    // MARK: Caching

    /// Starts a 720p-or-lower offline copy of a VOD while it plays. A video already downloaded by
    /// the user, or already in the cache, is left alone.
    func start(id: String, title: String, hlsURL: URL) {
        guard isEnabled, !id.isEmpty, tasks.count < 2, tasks[id] == nil, localURL(for: id) == nil,
              VideoDownloadManager.shared.localURL(for: id) == nil else { return }
        titles[id] = title
        let token = UUID()
        taskTokens[id] = token
        Task { [weak self] in
            guard let self else { return }
            let asset = AVURLAsset(url: hlsURL, options: [
                "AVURLAssetHTTPHeaderFieldsKey": ["User-Agent": InnerTube.userAgent(for: hlsURL)],
            ])
            let variants = (try? await asset.load(.variants)) ?? []
            guard let variant = Self.bestVariant(variants) else { return }
            guard !Task.isCancelled, self.taskTokens[id] == token else { return }
            let config = AVAssetDownloadConfiguration(asset: asset, title: title)
            config.primaryContentConfiguration.variantQualifiers = [AVAssetVariantQualifier(predicate: VideoDownloadManager.predicate(for: variant))]
            let task = self.session.makeAssetDownloadTask(downloadConfiguration: config)
            task.taskDescription = id
            self.tasks[id] = task
            task.resume()
        }
    }

    /// H.264 at 720p or the closest lower rendition; any variant if the video has no H.264.
    nonisolated static func bestVariant(_ variants: [AVAssetVariant]) -> AVAssetVariant? {
        let withHeight = variants.compactMap { variant -> (AVAssetVariant, Int)? in
            guard let size = variant.videoAttributes?.presentationSize else { return nil }
            return (variant, VideoDownloadManager.qualityHeight(width: size.width, height: size.height))
        }
        // Only H.264 packages are guaranteed to play back on iOS; skip VP9-only videos.
        let pool = withHeight.filter { $0.0.videoAttributes?.codecTypes.contains(kCMVideoCodecType_H264) == true }
        guard !pool.isEmpty else { return nil }
        return pool.filter { $0.1 <= 720 }.max { $0.1 < $1.1 }?.0 ?? pool.min { $0.1 < $1.1 }?.0
    }

    // MARK: Delegate callbacks (main actor)

    fileprivate func willDownload(id: String, to location: URL) {
        locations[id] = location
    }

    fileprivate func finished(id: String, error: Error?) {
        tasks[id] = nil
        // The video was removed while its task was finishing: don't resurrect its entry. (Not "no
        // token": the session is a background one, so a copy started before the app was relaunched
        // finishes with no token in this launch, and was deleted the moment it completed.)
        if removedIds.remove(id) != nil {
            if let location = locations.removeValue(forKey: id) { try? FileManager.default.removeItem(at: location) }
            titles[id] = nil
            taskTokens[id] = nil
            return
        }
        taskTokens[id] = nil
        guard let location = locations.removeValue(forKey: id) else { return }
        if let error {
            let cancelled = (error as? URLError)?.code == .cancelled || (error as NSError).code == NSURLErrorCancelled
            if cancelled || tasks[id] != nil { return }
            try? FileManager.default.removeItem(at: location)
            return
        }
        let relative = VideoDownloadManager.relative(location)
        let bytes = VideoDownloadManager.size(of: location)
        guard bytes > 0 else { try? FileManager.default.removeItem(at: location); return }
        let title = titles.removeValue(forKey: id)
            ?? LibraryStore.shared.data.videoHistory.first { $0.video.id == id }?.video.title
        entries[id] = Entry(id: id, title: title ?? id,
                            relativePath: relative, bytes: bytes, date: .now)
        save()
        trim(protectedID: VideoPlayerModel.shared.current?.id)
    }

    // MARK: Limits and clearing

    func trim(protectedID: String?) {
        var total = entries.values.reduce(0) { $0 + $1.bytes }
        for entry in entries.values.sorted(by: { $0.date < $1.date }) where total > limitBytes {
            guard entry.id != protectedID else { continue }
            try? FileManager.default.removeItem(at: Self.absolute(entry.relativePath))
            entries[entry.id] = nil
            total -= entry.bytes
        }
        entries = entries.filter { localURL(for: $0.key) != nil }
        save()
    }

    func remove(_ id: String) {
        if tasks[id] != nil { removedIds.insert(id) }
        tasks[id]?.cancel()
        tasks[id] = nil
        taskTokens[id] = nil
        titles[id] = nil
        if let entry = entries[id] { try? FileManager.default.removeItem(at: Self.absolute(entry.relativePath)) }
        entries[id] = nil
        save()
    }

    func clear() {
        let protectedID = VideoPlayerModel.shared.current?.id
        for (id, task) in tasks where id != protectedID {
            removedIds.insert(id)
            task.cancel()
            tasks[id] = nil
            taskTokens[id] = nil
            titles[id] = nil
        }
        for entry in entries.values where entry.id != protectedID {
            try? FileManager.default.removeItem(at: Self.absolute(entry.relativePath))
            entries[entry.id] = nil
        }
        save()
    }

    func setLimitMB(_ megabytes: Int) {
        UserDefaults.standard.set(max(0, megabytes), forKey: Self.limitKey)
        trim(protectedID: VideoPlayerModel.shared.current?.id)
    }

    func setEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: Self.enabledKey)
    }

    private func save() {
        guard !isWaitingForFile, let data = try? JSONEncoder().encode(entries) else { return }
        try? data.write(to: Self.metadataURL, options: .atomic)
    }

    /// The session's delegate, on the main queue like the manager.
    private final class Delegate: NSObject, AVAssetDownloadDelegate, @unchecked Sendable {
        weak var manager: VideoPlaybackCache?
        init(manager: VideoPlaybackCache) { self.manager = manager }

        nonisolated func urlSession(_ session: URLSession, assetDownloadTask: AVAssetDownloadTask, willDownloadTo location: URL) {
            let id = assetDownloadTask.taskDescription
            MainActor.assumeIsolated { if let id { manager?.willDownload(id: id, to: location) } }
        }

        nonisolated func urlSession(_ session: URLSession, assetDownloadTask: AVAssetDownloadTask, didFinishDownloadingTo location: URL) {
            let id = assetDownloadTask.taskDescription
            MainActor.assumeIsolated { if let id { manager?.willDownload(id: id, to: location) } }
        }

        nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
            guard task is AVAssetDownloadTask, let id = task.taskDescription else { return }
            MainActor.assumeIsolated { manager?.finished(id: id, error: error) }
        }

        nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
            MainActor.assumeIsolated {
                guard let manager else { return }
                Task {
                    manager.backgroundCompletion?()
                    manager.backgroundCompletion = nil
                }
            }
        }
    }
}
