import Foundation
import Observation
import Synchronization
import UIKit

/// How a song ended for the listener: the signal the player learns from.
nonisolated enum ListenOutcome: String, Codable, Sendable {
    /// Left early: under 30 seconds, or under a quarter of the song.
    case skipped
    /// Left in the middle: neither a skip nor a full listen.
    case partial
    /// Heard to the end (or nearly).
    case completed
}

/// The skip rule, apart from the player so it can be tested.
nonisolated enum SkipRule {
    /// Leaving before this many seconds is a skip...
    static let minimumSeconds: Double = 30
    /// ...as is leaving before this share of the song.
    static let minimumFraction = 0.25
    /// Hearing this share of the song counts as hearing it all.
    static let finishedFraction = 0.8

    /// `listened` is the time actually heard (seeking doesn't count); `duration` 0 means unknown;
    /// `ended` is true when the song reached its end (or crossfaded into the next one).
    static func outcome(listened: Double, duration: Double, ended: Bool) -> ListenOutcome {
        let listened = max(0, listened.isFinite ? listened : 0)
        let known = duration.isFinite && duration > 0
        if known, listened >= duration * finishedFraction { return .completed }
        let early = listened < minimumSeconds || (known && listened < duration * minimumFraction)
        if ended { return early ? .partial : .completed } // A seek to the end is not a real listen.
        return early ? .skipped : .partial
    }
}

/// A running score that fades with time: half of it is gone after `AffinityMath.halfLife`.
nonisolated struct AffinityScore: Codable, Hashable, Sendable {
    var value: Double = 0
    var updated: Date
    var skips: Int = 0
    var completions: Int = 0

    func value(at now: Date, halfLife: TimeInterval = AffinityMath.halfLife) -> Double {
        let age = max(0, now.timeIntervalSince(updated))
        return value * pow(0.5, age / halfLife)
    }

    mutating func add(_ delta: Double, at now: Date, halfLife: TimeInterval = AffinityMath.halfLife) {
        value = value(at: now, halfLife: halfLife) + delta
        updated = now
    }
}

/// What A! has learned about the listener's taste, kept on the device only.
nonisolated struct AffinityData: Codable, Sendable {
    var songs: [String: AffinityScore] = [:]
    var artists: [String: AffinityScore] = [:]
    /// "Don't play this song again", newest first, with the song so Settings can list it.
    var blocked: [Song] = []

    init() {}

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        songs = (try? c.decode([String: AffinityScore].self, forKey: .songs)) ?? [:]
        artists = (try? c.decode([String: AffinityScore].self, forKey: .artists)) ?? [:]
        blocked = (try? c.decode([Song].self, forKey: .blocked)) ?? []
    }
}

/// The scoring, apart from the store so it can be tested.
nonisolated enum AffinityMath {
    /// A month for a score to halve: last year's skips are forgiven, last week's are not.
    static let halfLife: TimeInterval = 30 * 24 * 3600
    /// A song at or below this is left out of radio and mixes (two recent skips and no full listen).
    static let songExcludeBelow = -1.5
    /// An artist at or below this is left out too (several skips across their songs).
    static let artistExcludeBelow = -3.0
    /// Kept per kind; the faintest scores are forgotten first.
    static let maximumEntries = 4000

    static func songDelta(_ outcome: ListenOutcome) -> Double {
        switch outcome { case .skipped: -1; case .partial: 0.25; case .completed: 1 }
    }

    static func artistDelta(_ outcome: ListenOutcome) -> Double {
        switch outcome { case .skipped: -0.4; case .partial: 0.1; case .completed: 0.5 }
    }

    /// The first credited artist, lowercased: "Amr Diab, Nancy" and "amr diab" are the same artist.
    static func artistKey(_ song: Song) -> String {
        let first = song.artist.components(separatedBy: CharacterSet(charactersIn: ",&،")).first ?? song.artist
        return first.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func record(_ outcome: ListenOutcome, for song: Song, in data: inout AffinityData, now: Date) {
        var s = data.songs[song.id] ?? AffinityScore(updated: now)
        s.add(songDelta(outcome), at: now)
        if outcome == .skipped { s.skips += 1 }
        if outcome == .completed { s.completions += 1 }
        data.songs[song.id] = s
        let key = artistKey(song)
        if !key.isEmpty {
            var a = data.artists[key] ?? AffinityScore(updated: now)
            a.add(artistDelta(outcome), at: now)
            if outcome == .skipped { a.skips += 1 }
            if outcome == .completed { a.completions += 1 }
            data.artists[key] = a
        }
        prune(&data.songs, now: now)
        prune(&data.artists, now: now)
    }

    private static func prune(_ scores: inout [String: AffinityScore], now: Date) {
        guard scores.count > maximumEntries else { return }
        let keep = scores.sorted { abs($0.value.value(at: now)) > abs($1.value.value(at: now)) }.prefix(maximumEntries * 9 / 10)
        scores = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
    }

    /// The song's own score plus a share of its artist's, faded to `now`.
    static func score(_ song: Song, in data: AffinityData, now: Date) -> Double {
        let own = data.songs[song.id]?.value(at: now) ?? 0
        let artist = data.artists[artistKey(song)]?.value(at: now) ?? 0
        return own + artist * 0.5
    }

    static func isExcluded(_ song: Song, in data: AffinityData, blocked: Set<String>, now: Date) -> Bool {
        if blocked.contains(song.id) { return true }
        if (data.songs[song.id]?.value(at: now) ?? 0) <= songExcludeBelow { return true }
        return (data.artists[artistKey(song)]?.value(at: now) ?? 0) <= artistExcludeBelow
    }

    /// For songs A! adds by itself (radio, mixes, autoplay): blocked songs never; songs and artists the
    /// listener keeps skipping are left out, and mildly disliked ones moved to the end. The rest keep
    /// their order. If leaving out the disliked songs would leave nothing, they stay, at the end.
    static func arrangeForAutoplay(_ songs: [Song], data: AffinityData, now: Date) -> [Song] {
        let blocked = Set(data.blocked.map(\.id))
        let allowed = songs.filter { !blocked.contains($0.id) }
        var liked: [Song] = [], disliked: [(Song, Double)] = [], excluded: [(Song, Double)] = []
        for song in allowed {
            let s = score(song, in: data, now: now)
            if isExcluded(song, in: data, blocked: blocked, now: now) { excluded.append((song, s)) }
            else if s < -0.3 { disliked.append((song, s)) }
            else { liked.append(song) }
        }
        let tail = disliked.sorted { $0.1 > $1.1 }.map(\.0)
        let kept = liked + tail
        return kept.isEmpty ? excluded.sorted { $0.1 > $1.1 }.map(\.0) : kept
    }
}

/// Writes `affinity.json` one snapshot at a time, newest wins (as `LibraryWriter` does).
nonisolated final class AffinityWriter: Sendable {
    let url: URL
    private let written = Mutex<Int>(0)
    init(url: URL) { self.url = url }

    func write(_ data: AffinityData, generation: Int) {
        written.withLock { last in
            guard generation > last, let encoded = try? JSONEncoder().encode(data) else { return }
            if (try? encoded.write(to: url, options: .atomic)) != nil { last = generation }
        }
    }
}

/// Learns from skips and full listens. Private: one file on the device, no server.
@MainActor
@Observable
final class AffinityStore {
    static let shared = AffinityStore()

    private(set) var data: AffinityData { didSet { scheduleSave() } }

    static let defaultURL: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("affinity.json")
    }()
    @ObservationIgnored private let fileURL: URL
    @ObservationIgnored private let writer: AffinityWriter
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    /// The file is there but couldn't be read (locked: launched before the first unlock after a
    /// reboot). Nothing is saved over it; the changes made meanwhile are kept here and applied to
    /// it once it has been read (`retryLockedLoad`).
    @ObservationIgnored private var whileLocked: [(inout AffinityData) -> Void]?

    init(fileURL: URL = AffinityStore.defaultURL) {
        self.fileURL = fileURL
        writer = AffinityWriter(url: fileURL)
        switch ProtectedFile.read(fileURL) {
        case .data(let raw): data = (try? JSONDecoder().decode(AffinityData.self, from: raw)) ?? AffinityData()
        case .missing: data = AffinityData()
        case .locked:
            data = AffinityData()
            whileLocked = []
        }
        observers.append(NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.flush() }
        })
        observers += ProtectedDataRetry.observe { [weak self] in self?.retryLockedLoad() }
    }

    /// Whether the file couldn't be read yet (and is not being written).
    var isWaitingForFile: Bool { whileLocked != nil }

    /// Reads the file that was locked at launch, and applies to it what was learned meanwhile.
    func retryLockedLoad() {
        guard let pending = whileLocked else { return }
        let read = ProtectedFile.read(fileURL)
        guard read != .locked else { return }
        var loaded = AffinityData()
        if case .data(let raw) = read, let decoded = try? JSONDecoder().decode(AffinityData.self, from: raw) { loaded = decoded }
        for edit in pending { edit(&loaded) }
        whileLocked = nil
        data = loaded
    }

    /// Every change goes through here, so one made while the file is locked can be made again on it
    /// (the first thousand: a phone that stays locked for days loses the rest, not the file).
    private func change(_ edit: @escaping (inout AffinityData) -> Void) {
        edit(&data)
        if let pending = whileLocked, pending.count < 1000 { whileLocked?.append(edit) }
    }

    func record(_ outcome: ListenOutcome, for song: Song, now: Date = .now) {
        guard !IncognitoMode.isOn else { return } // Incognito: nothing is recorded.
        change { AffinityMath.record(outcome, for: song, in: &$0, now: now) }
    }

    func score(_ song: Song, now: Date = .now) -> Double { AffinityMath.score(song, in: data, now: now) }

    func arrangeForAutoplay(_ songs: [Song], now: Date = .now) -> [Song] {
        AffinityMath.arrangeForAutoplay(songs, data: data, now: now)
    }

    // MARK: Don't play again

    var blockedIds: Set<String> { Set(data.blocked.map(\.id)) }

    func isBlocked(_ id: String) -> Bool { data.blocked.contains { $0.id == id } }

    func block(_ song: Song) {
        guard !isBlocked(song.id) else { return }
        change { data in
            guard !data.blocked.contains(where: { $0.id == song.id }) else { return }
            data.blocked.insert(song, at: 0)
        }
    }

    func unblock(_ id: String) { change { $0.blocked.removeAll { $0.id == id } } }

    /// Forgets the skips and listens; the "don't play" list stays (it has its own undo).
    func resetLearning() {
        change {
            $0.songs.removeAll()
            $0.artists.removeAll()
        }
    }

    var learnedSongCount: Int { data.songs.count }

    // MARK: Saving

    func flush() {
        saveTask?.cancel()
        guard whileLocked == nil else { return }
        generation += 1
        writer.write(data, generation: generation)
    }

    private func scheduleSave() {
        saveTask?.cancel()
        // Locked: writing now would replace what was learned before with what was learned since launch.
        guard whileLocked == nil else { return }
        generation += 1
        let snapshot = data, writer = writer, generation = generation
        saveTask = Task.detached(priority: .utility) {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            writer.write(snapshot, generation: generation)
        }
    }
}
