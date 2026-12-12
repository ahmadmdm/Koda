import Foundation
import Observation

/// A listen waiting to be sent to ListenBrainz. `listenedAt` is when playback started (UNIX seconds).
nonisolated struct ListenBrainzListen: Codable, Hashable, Sendable {
    var artist: String
    var track: String
    var release: String
    var durationMs: Int
    var mediaId: String?
    var streamed: Bool
    var listenedAt: Int?
}

/// The ListenBrainz wire format, after upstream Koda's `ListenBrainzProtocol.kt` and ListenBrainz's
/// own documentation (core API, JSON format and rate limiting pages on listenbrainz.readthedocs.io).
nonisolated enum ListenBrainzProtocol {
    static let apiRoot = URL(string: "https://api.listenbrainz.org")!
    /// `MAX_LISTENS_PER_REQUEST` is 1000; a smaller batch keeps one failure cheap.
    static let batchSize = 100
    /// `LISTEN_MINIMUM_TS`: the server refuses anything listened to before this.
    static let listenMinimumTimestamp = 1_033_430_400
    /// `MAX_DURATION_MS_LIMIT`, 24 days.
    static let maxDurationMs = 2_073_600_000
    static let player = "Koda"

    enum ListenType: String, Sendable { case single, `import`, playingNow = "playing_now" }

    /// Tokens are UUIDs today; anything token-shaped is accepted so a format change locks no one out.
    static func isTokenShaped(_ token: String) -> Bool {
        (8...128).contains(token.count) && token.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }

    private static func isVideoId(_ id: String) -> Bool {
        id.count == 11 && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }

    /// One listen in the submission format. A playing-now notice carries no `listened_at`.
    static func listen(_ l: ListenBrainzListen, clientVersion: String) -> [String: Any] {
        var info: [String: Any] = ["media_player": player, "submission_client": player]
        if !clientVersion.isEmpty {
            info["media_player_version"] = clientVersion
            info["submission_client_version"] = clientVersion
        }
        if (1...maxDurationMs).contains(l.durationMs) { info["duration_ms"] = l.durationMs }
        // Only songs streamed from YouTube Music name the service and a link; a file on the phone
        // has no online home, and the documentation says to leave both out for a private collection.
        if l.streamed, let id = l.mediaId, isVideoId(id) {
            info["music_service"] = "music.youtube.com"
            info["origin_url"] = "https://music.youtube.com/watch?v=\(id)"
        }
        var metadata: [String: Any] = ["artist_name": l.artist, "track_name": l.track]
        if !l.release.trimmingCharacters(in: .whitespaces).isEmpty { metadata["release_name"] = l.release }
        metadata["additional_info"] = info
        var listen: [String: Any] = ["track_metadata": metadata]
        if let at = l.listenedAt { listen["listened_at"] = at }
        return listen
    }

    /// The body for `POST /1/submit-listens`. One listen goes as `single`, more as `import`;
    /// `playing_now` always carries exactly one.
    static func submission(_ type: ListenType, _ listens: [ListenBrainzListen], clientVersion: String) -> Data? {
        guard !listens.isEmpty, type == .import || listens.count == 1 else { return nil }
        let body: [String: Any] = ["listen_type": type.rawValue,
                                   "payload": listens.map { listen($0, clientVersion: clientVersion) }]
        return try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    }

    static func queuedType(count: Int) -> ListenType { count == 1 ? .single : .import }

    /// `GET /1/validate-token`: the account name when the token is valid, nil when it is not.
    static func validatedUser(_ root: J) -> String? {
        guard root["valid"].bool == true, let name = root["user_name"].string?.trimmingCharacters(in: .whitespaces),
              !name.isEmpty else { return nil }
        return name
    }

    /// `GET /1/user/{user}/listen-count`: `payload.count`.
    static func listenCount(_ root: J) -> Int? {
        guard let count = root["payload"]["count"].int, count >= 0 else { return nil }
        return count
    }

    /// Seconds to wait before the next call, from the rate-limit headers. `X-RateLimit-Reset-In` is
    /// what the documentation recommends, as it survives a wrong device clock. 0 when calls may go on.
    static func waitSeconds(status: Int, remaining: String?, resetIn: String?) -> Int {
        let reset = resetIn.flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }.map { min(max($0, 0), 3600) }
        if status == 429 { return max(reset ?? 10, 1) }
        if remaining.flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }) == 0 { return reset ?? 1 }
        return 0
    }
}

/// Counts audible time of one play, and says once when it has become a listen: half the track or
/// four minutes, whichever is lower, for tracks longer than 30 seconds (ListenBrainz's rule, and
/// Last.fm's). Positions are the player's; a seek forward is not listening.
nonisolated struct ListenClock: Sendable {
    private(set) var occurrence: String?
    private(set) var startedAt = 0
    private(set) var listened: Double = 0
    private(set) var submitted = false
    private var lastPosition: Double = 0

    mutating func reset() { self = ListenClock() }

    /// True exactly once per play, when it counts as a listen.
    mutating func sample(id: String, position: Double, playing: Bool, duration: Double, now: Int) -> Bool {
        // A new song, or the same one started over (repeat one, or a seek back to the start).
        if id != occurrence || (position < 3 && lastPosition > 10) {
            reset()
            occurrence = id
            lastPosition = position
        }
        if playing {
            if startedAt == 0 { startedAt = now - Int(position) }
            let delta = position - lastPosition
            if delta > 0, delta < 3 { listened += delta }
        }
        lastPosition = position
        if !submitted, duration > 30, startedAt > 0, listened >= min(duration / 2, 240) {
            submitted = true
            return true
        }
        return false
    }
}

/// ListenBrainz scrobbling beside Last.fm and independent of it: its own switch, token (in the
/// Keychain) and offline queue. Only a user token is needed (listenbrainz.org/settings), checked with
/// `GET /1/validate-token` before it is saved. Sampled once a second by `Scrobbler`'s loop.
@MainActor
@Observable
final class ListenBrainzScrobbler {
    static let shared = ListenBrainzScrobbler()

    private static let keychainService = "com.koda.ios.listenbrainz"
    private static let keychainAccount = "token"
    private static let userKey = "listenbrainzUser"
    private static let countKey = "listenbrainzCount"

    private(set) var user: String? = UserDefaults.standard.string(forKey: userKey)
    private(set) var listenCount: Int? = UserDefaults.standard.object(forKey: countKey) as? Int
    private(set) var pendingCount = 0
    private(set) var lastError: String?
    private(set) var isBusy = false
    var enabled = UserDefaults.standard.object(forKey: "listenbrainzEnabled") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(enabled, forKey: "listenbrainzEnabled")
            clock.reset()
            announced = nil
        }
    }

    var isConnected: Bool { token != nil && user != nil }
    var active: Bool { Scrobbler.isAvailable && enabled && isConnected }

    @ObservationIgnored private var token: String?
    @ObservationIgnored private var queue: [ListenBrainzListen] = []
    @ObservationIgnored private var clock = ListenClock()
    @ObservationIgnored private var announced: String?
    @ObservationIgnored private var flushing = false
    @ObservationIgnored private var retryAfter = Date.distantPast
    @ObservationIgnored private var lastCallAt = Date.distantPast
    @ObservationIgnored private var rateLimitedUntil = Date.distantPast
    @ObservationIgnored private var queueWrite: Task<Void, Never>?

    private static let queueURL: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("listenbrainz-queue.json")
    }()

    private static var clientVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
    }

    init() {
        if let data = Keychain.read(service: Self.keychainService, account: Self.keychainAccount) {
            token = String(data: data, encoding: .utf8)
        }
        if let data = try? Data(contentsOf: Self.queueURL), let saved = try? JSONDecoder().decode([ListenBrainzListen].self, from: data) {
            queue = saved
            pendingCount = saved.count
        }
    }

    // MARK: Account

    /// Checks the token with ListenBrainz and saves it only when it is valid. A different account
    /// drops the previous account's queue, so no listen is ever sent under someone else's name.
    func connect(token raw: String) async {
        let candidate = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ListenBrainzProtocol.isTokenShaped(candidate) else {
            lastError = String(localized: "That doesn't look like a ListenBrainz user token.")
            return
        }
        isBusy = true
        lastError = nil
        defer { isBusy = false }
        do {
            let (status, data, _) = try await call("1/validate-token", token: candidate)
            guard status == 200 else { throw ListenBrainzError.status(status) }
            let root = J(data: data)
            guard root.exists else {
                // Not JSON, for example a browser check page in front of the API.
                lastError = String(localized: "ListenBrainz sent an unexpected answer. Try again later.")
                return
            }
            guard let name = ListenBrainzProtocol.validatedUser(root) else {
                lastError = String(localized: "ListenBrainz did not accept this token.")
                return
            }
            if name.caseInsensitiveCompare(user ?? "") != .orderedSame {
                setQueue([])
                listenCount = nil
                UserDefaults.standard.removeObject(forKey: Self.countKey)
            }
            Keychain.write(Data(candidate.utf8), service: Self.keychainService, account: Self.keychainAccount)
            token = candidate
            user = name
            UserDefaults.standard.set(name, forKey: Self.userKey)
            enabled = true
            retryAfter = .distantPast
            flush()
            await refreshCount()
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Forgets the token, the account and any unsent listens.
    func disconnect() {
        Keychain.delete(service: Self.keychainService, account: Self.keychainAccount)
        token = nil
        user = nil
        listenCount = nil
        UserDefaults.standard.removeObject(forKey: Self.userKey)
        UserDefaults.standard.removeObject(forKey: Self.countKey)
        setQueue([])
        clock.reset()
        announced = nil
        lastError = nil
    }

    func refreshCount() async {
        // `appending(path:)` percent-encodes the name.
        guard let token, let user,
              let (status, data, _) = try? await call("1/user/\(user)/listen-count", token: token), status == 200,
              let count = ListenBrainzProtocol.listenCount(J(data: data)) else { return }
        listenCount = count
        UserDefaults.standard.set(count, forKey: Self.countKey)
    }

    // MARK: Listening

    /// Called once a second by `Scrobbler`'s loop.
    func sample() {
        guard !IncognitoMode.isOn else { clock.reset(); announced = nil; return } // Incognito: no listens, no sending.
        let player = MusicPlayer.shared
        guard active, let song = player.current, !song.isVideo else { clock.reset(); announced = nil; return }
        let artist = song.artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = song.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !artist.isEmpty, !title.isEmpty else { clock.reset(); return }
        let duration = player.duration > 0 ? player.duration : Double(song.duration ?? 0)
        let playing = player.isPlaying && !player.isLoading
        let counted = clock.sample(id: song.id, position: player.currentTime, playing: playing,
                                   duration: duration, now: Int(Date().timeIntervalSince1970))
        if clock.occurrence != announced { announced = nil }
        var listen = ListenBrainzListen(artist: artist, track: title, release: song.album ?? "",
                                        durationMs: duration > 0 ? Int(duration * 1000) : 0,
                                        mediaId: song.isLocal ? nil : song.id, streamed: !song.isLocal, listenedAt: nil)
        if playing, announced == nil {
            announced = clock.occurrence
            // Best effort, like Last.fm's now playing: nothing is queued for it.
            if let token, let body = ListenBrainzProtocol.submission(.playingNow, [listen], clientVersion: Self.clientVersion) {
                Task { _ = try? await self.call("1/submit-listens", token: token, body: body) }
            }
        }
        if counted, clock.startedAt >= ListenBrainzProtocol.listenMinimumTimestamp {
            listen.listenedAt = clock.startedAt
            enqueue(listen)
        }
        if !queue.isEmpty, Date() >= retryAfter { flush() }
    }

    // MARK: Queue

    private func enqueue(_ listen: ListenBrainzListen) {
        var next = queue + [listen]
        if next.count > 5000 { next.removeFirst(next.count - 5000) }
        setQueue(next)
        retryAfter = .distantPast
        flush()
    }

    private func setQueue(_ new: [ListenBrainzListen]) {
        queue = new
        pendingCount = new.count
        let snapshot = new, url = Self.queueURL
        let previous = queueWrite
        // One write at a time, in order, so an older queue never lands on disk after a newer one.
        queueWrite = Task.detached(priority: .utility) {
            await previous?.value
            if let data = try? JSONEncoder().encode(snapshot) { try? data.write(to: url, options: .atomic) }
        }
    }

    /// Sends the queue oldest first, a batch at a time, saving after each acknowledgement so a listen
    /// is never sent twice. A batch refused as malformed (400) is retried one listen at a time, and a
    /// single listen still refused is dropped, or it would block every listen behind it. Network
    /// failures, rate limits and server errors keep the queue and try again in 5 minutes.
    func flush() {
        guard active, !flushing, !queue.isEmpty, let token else { return }
        flushing = true
        Task {
            defer { flushing = false }
            var batchSize = ListenBrainzProtocol.batchSize
            while active, !queue.isEmpty {
                let batch = Array(queue.prefix(batchSize))
                guard let body = ListenBrainzProtocol.submission(ListenBrainzProtocol.queuedType(count: batch.count), batch,
                                                                clientVersion: Self.clientVersion) else { return }
                do {
                    let (status, data, _) = try await call("1/submit-listens", token: token, body: body)
                    switch status {
                    // Only ListenBrainz's own "ok" counts: a 200 page from something in front of the
                    // API (a browser check) must not drop listens that were never received.
                    case 200 where J(data: data)["status"].string == "ok":
                        if queue.starts(with: batch) { setQueue(Array(queue.dropFirst(batch.count))) }
                        lastError = nil
                    case 200:
                        throw ListenBrainzError.unexpected
                    case 400 where batch.count > 1:
                        batchSize = 1
                    case 400:
                        if queue.starts(with: batch) { setQueue(Array(queue.dropFirst(1))) }
                        lastError = String(localized: "ListenBrainz refused a listen, so it was left out.")
                    default:
                        throw ListenBrainzError.status(status)
                    }
                } catch {
                    if !(error is URLError) { lastError = error.localizedDescription }
                    retryAfter = Date().addingTimeInterval(300)
                    return
                }
            }
        }
    }

    // MARK: Calls

    /// One API call, paced to the documented one call a second and to the rate-limit headers.
    /// 401 means the token was revoked: it is forgotten, the queue is kept for when it comes back.
    private func call(_ path: String, token: String, body: Data? = nil) async throws -> (Int, Data, HTTPURLResponse?) {
        let limit = rateLimitedUntil.timeIntervalSinceNow
        if limit > 60 { throw ListenBrainzError.rateLimited }
        let wait = max(limit, lastCallAt.addingTimeInterval(1).timeIntervalSinceNow)
        if wait > 0 { try await Task.sleep(for: .seconds(wait)) }
        lastCallAt = Date()
        var request = URLRequest(url: ListenBrainzProtocol.apiRoot.appending(path: path), timeoutInterval: 25)
        request.setValue("Koda-iOS/\(Self.clientVersion) ( https://github.com/Ivorisnoob/Koda )", forHTTPHeaderField: "User-Agent")
        request.setValue("Token \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        let seconds = ListenBrainzProtocol.waitSeconds(status: status,
                                                       remaining: http?.value(forHTTPHeaderField: "X-RateLimit-Remaining"),
                                                       resetIn: http?.value(forHTTPHeaderField: "X-RateLimit-Reset-In"))
        if seconds > 0 { rateLimitedUntil = Date().addingTimeInterval(Double(seconds)) }
        if status == 401, token == self.token {
            Keychain.delete(service: Self.keychainService, account: Self.keychainAccount)
            self.token = nil
            lastError = String(localized: "ListenBrainz no longer accepts this token. Paste a new one.")
            throw ListenBrainzError.status(401)
        }
        return (status, data, http)
    }
}

nonisolated enum ListenBrainzError: LocalizedError, Sendable {
    case status(Int)
    case rateLimited
    case unexpected

    var errorDescription: String? {
        switch self {
        case .status(let code): String(localized: "ListenBrainz answered with error \(code).")
        case .rateLimited: String(localized: "ListenBrainz asked Koda to wait. Listens will be sent later.")
        case .unexpected: String(localized: "ListenBrainz sent an unexpected answer. Try again later.")
        }
    }
}
