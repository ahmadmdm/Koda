import Foundation
import Observation

/// The small JSON snapshots that make Home, search results and watch pages appear immediately,
/// including with no connection. Every successful load replaces its snapshot; the views fall back
/// to it only when they have nothing newer.
@MainActor
@Observable
final class OfflineStore {
    static let shared = OfflineStore()

    private let directory: URL

    init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        directory = base.appendingPathComponent("Offline", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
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

    func saveSearch<T: Encodable>(_ value: T, key: String) { save(value, key: "search-\(fileName(key))") }
    func search<T: Decodable>(_ type: T.Type, key: String) -> T? { load(type, key: "search-\(fileName(key))") }

    // MARK: Paths

    private func url(for key: String) -> URL { directory.appendingPathComponent(fileName(key) + ".json") }

    /// A filesystem-safe, deterministic name (FNV-1a, since Swift's hashValue is seeded per launch).
    private func fileName(_ key: String) -> String {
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
