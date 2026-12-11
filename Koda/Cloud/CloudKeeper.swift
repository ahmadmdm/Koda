import Foundation

/// Keep offline (Koda for Android's `data/OfflineKeeper.kt`): the songs of each saved album,
/// saved playlist and own playlist kept offline are downloaded on this device. A kept item's songs
/// are read again when the app starts and once a day; a read that comes back empty, or less than
/// half as long as the last, is taken for a failed one. Marks from another device wait for a network
/// that isn't metered. When a mark goes, only the songs the keeper downloaded itself and no other kept
/// item holds are deleted.
@MainActor
final class CloudKeeper {
    static let shared = CloudKeeper()

    private struct File: Codable {
        var songs: [String: [Song]] = [:]
        var readAt: [String: Date] = [:]
        var downloaded: Set<String> = []
        var markedHere: Set<String> = []
    }

    private var file = File()
    private var running: Task<Void, Never>?
    private var again = false

    private static var url: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("cloud", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("keep_offline.json")
    }

    func start() {
        if let d = try? Data(contentsOf: Self.url), let f = try? JSONDecoder().decode(File.self, from: d) { file = f }
        reconsider()
        Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(24 * 3600))
                self?.reconsider()
            }
        }
    }

    /// A mark set on this device downloads at once, on any network.
    func markedHere(_ key: String) { file.markedHere.insert(key); save() }

    func reconsider() {
        if running != nil { again = true; return }
        running = Task { [weak self] in
            await self?.runOnce()
            guard let self else { return }
            self.running = nil
            if self.again { self.again = false; self.reconsider() }
        }
    }

    private func save() { if let d = try? JSONEncoder().encode(file) { try? d.write(to: Self.url, options: .atomic) } }

    private func runOnce() async {
        let cloud = KodaCloud.shared
        let library = LibraryStore.shared
        let saved = Set(library.data.savedCollections.compactMap(CloudLibraryMap.savedKey))
        // A mark counts only while its item is saved; own playlists while they exist.
        let marks = cloud.keptOffline.filter { key in
            if key.hasPrefix("own:") { return library.data.playlists.contains { "own:" + CloudLibraryMap.canonicalUUID($0.id) == key } }
            return saved.contains(key)
        }
        for key in marks {
            let fresh = file.readAt[key].map { Date().timeIntervalSince($0) < 24 * 3600 } ?? false
            var songs = file.songs[key] ?? []
            if !fresh || songs.isEmpty {
                let read = await self.read(key)
                if !read.isEmpty && read.count * 2 >= songs.count { songs = read }
                file.songs[key] = songs
                file.readAt[key] = Date()
            }
            let waitForWiFi = NetworkStatus.shared.isExpensive && !file.markedHere.contains(key)
            if waitForWiFi || !NetworkStatus.shared.isOnline { continue }
            let missing = songs.filter { CloudLibraryMap.travels($0) && !DownloadManager.shared.isDownloaded($0.id) && DownloadManager.shared.active[$0.id] == nil }
            for s in missing { file.downloaded.insert(s.id) }
            if !missing.isEmpty { DownloadManager.shared.download(missing) }
        }
        // Marks gone: delete what the keeper downloaded that no kept item holds.
        let held = Set(marks.flatMap { file.songs[$0] ?? [] }.map(\.id))
        for key in file.songs.keys where !marks.contains(key) { file.songs[key] = nil; file.readAt[key] = nil; file.markedHere.remove(key) }
        for id in file.downloaded where !held.contains(id) {
            if DownloadManager.shared.isDownloaded(id) { DownloadManager.shared.delete(id, bySmartDownloads: true) }
            file.downloaded.remove(id)
        }
        save()
    }

    private func read(_ key: String) async -> [Song] {
        if key.hasPrefix("own:") {
            return LibraryStore.shared.data.playlists.first { "own:" + CloudLibraryMap.canonicalUUID($0.id) == key }?.songs ?? []
        }
        let id = key.hasPrefix("album:") ? String(key.dropFirst(6)) : "VL" + key.dropFirst(9)
        return (try? await MusicAPI.collection(id).songs) ?? []
    }

    /// Whether a kept item's songs wait for Wi-Fi here.
    func isWaitingForWiFi(_ key: String) -> Bool {
        KodaCloud.shared.keptOffline.contains(key) && NetworkStatus.shared.isExpensive && !file.markedHere.contains(key)
    }
}
