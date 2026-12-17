import Foundation
import Observation

/// The small JSON snapshots that make Home, search results and watch pages appear immediately,
/// including with no connection. Every successful load replaces its snapshot; the views fall back
/// to it only when they have nothing newer.
@MainActor
@Observable
final class OfflineStore {
    static let shared = OfflineStore()

    nonisolated private let directory: URL

    /// The most snapshots kept. Every watch page, transcript and search opened leaves one (tens of
    /// kilobytes), in Application Support, which iOS never purges: without a bound the folder grows
    /// for as long as the app is used. Home's snapshots are rewritten on each load, so they stay.
    nonisolated static let maximumFiles = 400

    init(directory customDirectory: URL? = nil) {
        directory = customDirectory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Offline", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let directory = directory
        Task.detached(priority: .background) { Self.prune(directory, keeping: Self.maximumFiles) }
    }

    /// Removes all but the `limit` most recently written snapshots.
    nonisolated static func prune(_ directory: URL, keeping limit: Int) {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey],
                                                  options: .skipsHiddenFiles)) ?? []
        guard files.count > limit else { return }
        let dated = files.map { ($0, (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast) }
        for (file, _) in dated.sorted(by: { $0.1 > $1.1 }).dropFirst(limit) { try? fm.removeItem(at: file) }
    }

    // MARK: Generic

    func save<T: Encodable>(_ value: T, key: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        try? data.write(to: url(for: key), options: .atomic)
    }

    func load<T: Decodable>(_ type: T.Type, key: String) -> T? {
        guard let data = try? Data(contentsOf: url(for: key)) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    /// `load`, read and decoded off the main thread: for snapshots big enough that decoding them would
    /// cost frames (a Subscriptions feed of hundreds of videos, restored during launch).
    @concurrent nonisolated func loadInBackground<T: Decodable & Sendable>(_ type: T.Type, key: String) async -> T? {
        guard let data = try? Data(contentsOf: url(for: key)) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    func date(for key: String) -> Date? {
        (try? url(for: key).resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }

    func clear() {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in files { try? FileManager.default.removeItem(at: file) }
    }

    func remove(key: String) {
        try? FileManager.default.removeItem(at: url(for: key))
    }

    // MARK: Named snapshots

    func saveMusicHome(_ snapshot: MusicHomeSnapshot, key: String) { save(snapshot, key: "music-home-\(fileName(key))") }
    func musicHome(key: String) -> MusicHomeSnapshot? { load(MusicHomeSnapshot.self, key: "music-home-\(fileName(key))") }
    func musicHomeDate(key: String) -> Date? { date(for: "music-home-\(fileName(key))") }

    func saveVideoHome(_ shelves: [VideoShelf], key: String) { save(shelves, key: "video-home-\(fileName(key))") }
    func videoHome(key: String) -> [VideoShelf]? { load([VideoShelf].self, key: "video-home-\(fileName(key))") }
    func videoHomeDate(key: String) -> Date? { date(for: "video-home-\(fileName(key))") }

    func saveWatch(_ details: WatchDetails) { save(details, key: "watch-\(fileName(details.id))") }
    func saveTranscript(_ cues: [CaptionCue], id: String) { save(cues, key: "transcript-\(fileName(id))") }
    func transcript(id: String) -> [CaptionCue]? { load([CaptionCue].self, key: "transcript-\(fileName(id))") }
    func watch(id: String) -> WatchDetails? { load(WatchDetails.self, key: "watch-\(fileName(id))") }
    func watchDate(id: String) -> Date? { date(for: "watch-\(fileName(id))") }

    @concurrent nonisolated func saveSearchInBackground<T: Encodable & Sendable>(_ value: T, key: String) async {
        guard let data = try? JSONEncoder().encode(value), !Task.isCancelled else { return }
        try? data.write(to: url(for: "search-\(fileName(key))"), options: .atomic)
    }

    nonisolated func searchInBackground<T: Decodable & Sendable>(_ type: T.Type, key: String) async -> T? {
        await loadInBackground(type, key: "search-\(fileName(key))")
    }

    // MARK: Paths

    nonisolated private func url(for key: String) -> URL { directory.appendingPathComponent(fileName(key) + ".json") }

    /// A filesystem-safe, deterministic name (FNV-1a, since Swift's hashValue is seeded per launch).
    nonisolated private func fileName(_ key: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in key.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
        return String(hash, radix: 16)
    }
}

nonisolated struct MusicHomeSnapshot: Codable, Sendable {
    var home: MusicHome
    var quickPicks: [Song]
    var tasteShelf: MusicShelf?
    var date: Date
}

nonisolated struct SearchSnapshot<Value: Codable & Sendable>: Codable, Sendable {
    var value: Value
    var date: Date
}
