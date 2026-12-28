import Foundation
import Observation
import UIKit

/// A bounded, user-clearable cache of the audio the player streams. A song is downloaded once
/// into `Caches/KodaPlayback` before (or while) it plays, so a dropped connection, a tunnel or a
/// weak car Bluetooth link doesn't end the queue; the next songs are cached ahead while the
/// current one plays. Video streams are not stored here (HLS needs the download/proxy path).
@MainActor
@Observable
final class PlaybackCache {
    nonisolated struct Entry: Codable, Hashable, Identifiable, Sendable {
        var id: String
        var title: String
        var artist: String
        var bytes: Int64
        var date: Date
        /// The stream's `loudnessDb`, for volume normalisation when the copy plays (absent in
        /// entries written before it was kept).
        var loudness: Double? = nil
    }

    static let shared = PlaybackCache()

    static let enabledKey = "playbackCache"
    static let limitKey = "playbackCacheMB"
    static let defaultLimitMB = 1024
    static let limitsMB = [0, 256, 512, 1024, 2048, 4096]

    private(set) var entries: [String: Entry] = [:]

    @ObservationIgnored private var tasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var taskTokens: [String: UUID] = [:]
    /// playback-cache.json is there but couldn't be read (locked: launched before the first unlock
    /// after a reboot). Saving would drop the entry of every song cached before, and with it the
    /// loudness its volume is normalised by; it is read again once it opens (`retryLockedLoad`).
    @ObservationIgnored private var isWaitingForFile = false

    nonisolated static let directory: URL = {
        var dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("KodaPlayback", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
        return dir
    }()

    private nonisolated static var metadataURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("playback-cache.json")
    }

    var isEnabled: Bool { UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true }
    var limitMB: Int {
        if let stored = UserDefaults.standard.object(forKey: Self.limitKey) as? Int { return max(0, stored) }
        return Self.defaultLimitMB
    }
    var limitBytes: Int64 { Int64(limitMB) * 1024 * 1024 }
    var totalBytes: Int64 { entries.values.reduce(0) { $0 + $1.bytes } }
    var sortedEntries: [Entry] { entries.values.sorted { $0.date > $1.date } }

    init() {
        switch ProtectedFile.read(Self.metadataURL) {
        case .missing: break
        case .locked: isWaitingForFile = true
        case .data(let data):
            if let decoded = try? JSONDecoder().decode([String: Entry].self, from: data) { entries = decoded }
        }
        ProtectedDataRetry.observe { [weak self] in self?.retryLockedLoad() }
        if !isWaitingForFile { tidy(protecting: nil) }
    }

    /// The system can purge Caches: forget entries whose file is gone, then keep under the limit.
    private func tidy(protecting id: String?) {
        let present = entries.filter { localURL(for: $0.key) != nil }
        if present.count != entries.count {
            entries = present
            save()
        }
        trim(protectedID: id)
    }

    /// Reads the file that was locked at launch; songs cached meanwhile keep their newer entries.
    func retryLockedLoad() {
        guard isWaitingForFile else { return }
        let read = ProtectedFile.read(Self.metadataURL)
        guard read != .locked else { return }
        isWaitingForFile = false
        var stored: [String: Entry] = [:]
        if case .data(let data) = read { stored = (try? JSONDecoder().decode([String: Entry].self, from: data)) ?? [:] }
        entries = stored.merging(entries) { _, newer in newer }
        save()
        tidy(protecting: MusicPlayer.shared.current?.id)
    }

    // MARK: Files

    nonisolated static func fileName(for id: String) -> String {
        id.replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_") + ".m4a"
    }

    func localURL(for id: String) -> URL? {
        let url = Self.directory.appendingPathComponent(Self.fileName(for: id))
        guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize), size > 0 else { return nil }
        return url
    }

    /// The loudness of the stream the copy was made from, when it was known.
    func loudness(for id: String) -> Double? { entries[id]?.loudness }

    /// A progressive audio stream; HLS manifests and playlists are not files and are left alone.
    nonisolated static func isCacheable(_ url: URL) -> Bool {
        guard url.scheme == "https" else { return false }
        if url.path.hasSuffix(".m3u8") || url.host?.hasPrefix("manifest.") == true { return false }
        let text = url.absoluteString.lowercased()
        return !text.contains("mime=application%2fx-mpegurl") && !text.contains("mime=application/x-mpegurl")
    }

    // MARK: Caching

    /// The local copy when it is already there; otherwise starts a download and waits up to
    /// `wait` seconds for it (0 starts it in the background and returns nil).
    func prepare(url: URL, song: Song, loudness: Double? = nil, wait: Double = 8) async -> URL? {
        if let local = localURL(for: song.id) { return local }
        guard isEnabled, Self.isCacheable(url) else { return nil }
        start(url: url, song: song, loudness: loudness)
        guard wait > 0 else { return nil }
        let deadline = Date().addingTimeInterval(wait)
        while Date() < deadline {
            if Task.isCancelled { return nil }
            if let local = localURL(for: song.id) { return local }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return localURL(for: song.id)
    }

    /// Starts caching without waiting (the next songs, or a play that fell back to streaming).
    func prefetch(url: URL, song: Song, loudness: Double? = nil) {
        guard isEnabled, localURL(for: song.id) == nil, Self.isCacheable(url) else { return }
        start(url: url, song: song, loudness: loudness)
    }

    private func start(url: URL, song: Song, loudness: Double?) {
        guard tasks[song.id] == nil else { return }
        let target = Self.directory.appendingPathComponent(Self.fileName(for: song.id))
        let id = song.id
        let token = UUID()
        taskTokens[id] = token
        tasks[id] = Task { [weak self] in
            defer {
                if let self, self.taskTokens[id] == token {
                    self.taskTokens[id] = nil
                    self.tasks[id] = nil
                }
            }
            do {
                let bytes = try await DownloadManager.fetchRanged(
                    url, userAgent: InnerTube.userAgent(for: url), progress: { _ in }, to: target)
                guard !Task.isCancelled, let self, self.isEnabled, bytes > 0 else { return }
                self.record(song, bytes: bytes, loudness: loudness)
            } catch {
                // A cancelled or failed cache write leaves no entry; the player simply streams.
                try? FileManager.default.removeItem(at: target)
            }
        }
    }

    private func record(_ song: Song, bytes: Int64, loudness: Double?) {
        entries[song.id] = Entry(id: song.id, title: song.title, artist: song.artist,
                                 bytes: bytes, date: .now, loudness: loudness)
        save()
        trim(protectedID: MusicPlayer.shared.current?.id)
    }

    // MARK: Eviction and clearing

    /// Keeps the cache under its limit, oldest first, never removing the song playing now.
    func trim(protectedID: String?) {
        let limit = limitBytes
        var protectedSize: Int64 = 0
        var files: [(url: URL, size: Int64, date: Date)] = []
        for url in (try? FileManager.default.contentsOfDirectory(
            at: Self.directory, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey])) ?? [] {
            guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
                  let size = values.fileSize, size > 0 else { continue }
            if let protectedID, url.lastPathComponent == Self.fileName(for: protectedID) {
                protectedSize = Int64(size)
                continue
            }
            files.append((url, Int64(size), values.contentModificationDate ?? .distantPast))
        }
        var total = files.reduce(0) { $0 + $1.size }
        // The protected song counts toward the limit too, so the budget stays honest; it is just
        // never the file chosen for eviction.
        var evicted = Set<String>()
        for file in files.sorted(by: { $0.date < $1.date }) where total + protectedSize > limit {
            try? FileManager.default.removeItem(at: file.url)
            total -= file.size
            evicted.insert(file.url.lastPathComponent)
            if let id = entries.first(where: { Self.fileName(for: $0.key) == file.url.lastPathComponent })?.key {
                entries[id] = nil
            }
        }
        // Forget entries whose file is gone (purged by the system or evicted above), including
        // orphan files that have no entry at all.
        let onDisk = Set(files.map(\.url.lastPathComponent).filter { !evicted.contains($0) })
            .union(protectedSize > 0 ? [Self.fileName(for: protectedID ?? "")] : [])
        let kept = entries.filter { onDisk.contains(Self.fileName(for: $0.key)) }
        if kept.count != entries.count {
            entries = kept
            save()
        }
    }

    func remove(_ id: String) {
        tasks[id]?.cancel()
        tasks[id] = nil
        taskTokens[id] = nil
        try? FileManager.default.removeItem(at: Self.directory.appendingPathComponent(Self.fileName(for: id)))
        entries[id] = nil
        save()
    }

    func clear() {
        for task in tasks.values { task.cancel() }
        tasks = [:]
        taskTokens = [:]
        // Keep the song in the player's open file; deleting it under AVPlayer could stall a seek.
        let protectedName = MusicPlayer.shared.current.map { Self.fileName(for: $0.id) }
        let files = (try? FileManager.default.contentsOfDirectory(at: Self.directory, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.lastPathComponent != protectedName {
            try? FileManager.default.removeItem(at: file)
        }
        entries = entries.filter { Self.fileName(for: $0.key) == protectedName }
        save()
    }

    func setLimitMB(_ megabytes: Int) {
        UserDefaults.standard.set(max(0, megabytes), forKey: Self.limitKey)
        trim(protectedID: MusicPlayer.shared.current?.id)
    }

    func setEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: Self.enabledKey)
    }

    private func save() {
        guard !isWaitingForFile, let data = try? JSONEncoder().encode(entries) else { return }
        try? data.write(to: Self.metadataURL, options: .atomic)
    }
}
