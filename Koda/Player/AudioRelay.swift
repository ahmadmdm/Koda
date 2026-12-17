import Foundation

/// Songs YouTube refuses on this connection, played through the install server instead
/// (tools/ota-installer, `ota/relay.py`).
///
/// Some mobile carriers' addresses are placed by YouTube in another country (a Saudi 5G connection seen as
/// Albania), and there some songs are "unavailable" to every client the app tries. Only then, and only for
/// music audio, the app asks the server (`/api/relay/check/<id>`) and plays its relayed copy of the song's
/// AAC audio (`/api/relay/audio/<id>?k=<app key>`). The key is the one the update check sends: AVPlayer and
/// the playback cache fetch the URL without custom headers, so it travels in the query, as the server's
/// build downloads do. Builds without a key (Xcode, simulator) never use the relay.
nonisolated enum AudioRelay {
    static let enabledKey = "relayBlockedSongs"
    static let keyHeader = UpdateChecker.keyHeader

    /// The setting in Settings › Music playback: off unless the user turns it on, so nothing plays
    /// through the server by default.
    static var isEnabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? false }

    /// The app key from this build's bundle; nil when the build has none.
    static var key: String? { UpdateChecker.appKey }

    /// Whether a refused song can be tried through the server at all.
    static var isAvailable: Bool { isEnabled && key != nil }

    /// The install server: the update check's scheme and host.
    static var baseURL: URL {
        var c = URLComponents(url: UpdateChecker.endpoint, resolvingAgainstBaseURL: false)!
        c.path = ""
        c.query = nil
        return c.url!
    }

    /// YouTube's 11-character ids only: the id goes into a path on the server.
    static func isValidID(_ id: String) -> Bool {
        id.utf8.count == 11 && id.unicodeScalars.allSatisfy {
            ("A"..."Z").contains($0) || ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" || $0 == "_"
        }
    }

    static func audioURL(videoId: String, key: String, base: URL = baseURL) -> URL? {
        guard isValidID(videoId) else { return nil }
        var c = URLComponents(url: base.appendingPathComponent("api/relay/audio/\(videoId)"), resolvingAgainstBaseURL: false)
        // The key is URL-safe base64 (`UpdateChecker.parseKey` accepts nothing else), so it needs no escaping.
        c?.queryItems = [URLQueryItem(name: "k", value: key)]
        return c?.url
    }

    static func checkURL(videoId: String, base: URL = baseURL) -> URL? {
        guard isValidID(videoId) else { return nil }
        return base.appendingPathComponent("api/relay/check/\(videoId)")
    }

    /// Whether `url` is a relayed stream (for the log).
    static func isRelayed(_ url: URL) -> Bool {
        url.host() == baseURL.host() && url.path().hasPrefix("/api/relay/")
    }

    /// What `/api/relay/check/<id>` answers.
    struct Check: Decodable, Sendable {
        var ok: Bool
        var reason: String?
        var duration: Double?
    }

    static func decodeCheck(_ data: Data) -> Check? {
        try? JSONDecoder().decode(Check.self, from: data)
    }

    /// The song's audio through the server, as a stream the player uses like any other; nil when the relay
    /// is off, the build has no key, or the server can't play it either.
    @concurrent static func stream(videoId: String) async -> StreamInfo? {
        guard isEnabled, let key, let check = checkURL(videoId: videoId),
              let audio = audioURL(videoId: videoId, key: key) else { return nil }
        var request = URLRequest(url: check)
        request.setValue(key, forHTTPHeaderField: keyHeader)
        // The server tries several YouTube clients when its address meets a bot check.
        request.timeoutInterval = 30
        request.cachePolicy = .reloadIgnoringLocalCacheData
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200, let answer = decodeCheck(data) else {
                AppLog.event(.player, "relay \(videoId): HTTP \(code)")
                return nil
            }
            guard answer.ok else {
                AppLog.event(.player, "relay \(videoId): refused (\(String((answer.reason ?? "-").prefix(80))))")
                return nil
            }
            AppLog.event(.player, "relay \(videoId): OK duration=\(Int(answer.duration ?? 0))")
            return StreamInfo(audioURL: audio, lowAudioURL: audio, hlsURL: nil, title: "", author: "",
                              duration: answer.duration ?? 0, loudnessDb: nil, isLive: false, thumbnail: nil,
                              captions: [], originalAudioLanguage: nil)
        } catch {
            AppLog.error(.player, "relay \(videoId) failed", error)
            return nil
        }
    }
}
