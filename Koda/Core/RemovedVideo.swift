import Foundation
import Observation

/// A generic "unavailable" response may be transient. Only an explicit uploader
/// removal ends the watch request. Never infer removal from missing metadata.
nonisolated struct RemovedVideo: LocalizedError {
    var errorDescription: String? { String(localized: "The uploader removed this video.") }

    static func matches(_ reason: String) -> Bool {
        // Foundation's diacriticInsensitive folding retains some Arabic marks.
        let letters = reason.precomposedStringWithCanonicalMapping.unicodeScalars.filter {
            !CharacterSet.nonBaseCharacters.contains($0)
        }
        let text = String(letters).lowercased()
        return text.contains("this video has been removed by the uploader")
            || text.contains("تمت إزالة هذا الفيديو من قبل القائم بالتحميل")
    }
}

/// Device-local, bounded negative cache. Only confirmed removals are remembered.
/// Never edit the user's saved lists or send this information to another device.
@MainActor @Observable final class RemovedVideoStore {
    static let shared = RemovedVideoStore()
    private static let key = "removedVideoDates"
    private static let lifetime: TimeInterval = 30 * 86400
    private let defaults: UserDefaults
    private var dates: [String: Date]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        dates = defaults.dictionary(forKey: Self.key) as? [String: Date] ?? [:]
    }

    func contains(_ id: String, now: Date = .now) -> Bool {
        guard let date = dates[id] else { return false }
        return now.timeIntervalSince(date) < Self.lifetime
    }

    func remember(_ id: String, now: Date = .now) {
        guard AppState.videoID(id) == id else { return }
        dates = dates.filter { now.timeIntervalSince($0.value) < Self.lifetime }
        dates[id] = now
        if dates.count > 300, let oldest = dates.min(by: { $0.value < $1.value }) {
            dates[oldest.key] = nil
        }
        defaults.set(dates, forKey: Self.key)
    }

    func restore(_ id: String) {
        guard dates.removeValue(forKey: id) != nil else { return }
        defaults.set(dates, forKey: Self.key)
    }
}
