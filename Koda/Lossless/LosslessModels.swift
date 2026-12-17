import CryptoKit
import Foundation

/// One lossless server the listener added, in the order they ranked it (port of upstream
/// `LosslessServer.kt`).
///
/// `id` is made once when the server is added and never changes, so what was learnt about a server
/// (a refusal, a pause, the last test) follows it through a rename or a move up the list. `name` is
/// the listener's own label; blank means "call it by its host". The address carries the server's
/// access token (`https://host/a/TOKEN`) and `secret` signs requests, so the list lives in the
/// Keychain (`LosslessSettings`) and neither is ever logged: log `displayName` or `host`.
nonisolated struct LosslessServer: Codable, Hashable, Identifiable, Sendable {
    var id: String
    var name: String = ""
    var url: String
    var secret: String = ""
    var enabled: Bool = true

    /// How many servers a list may hold. More is a lookup nobody waits for.
    static let maxServers = 8

    static func newId() -> String { UUID().uuidString.lowercased() }

    /// The host alone, for anything that must never show the token.
    var host: String? {
        guard let host = URLComponents(string: url.trimmingCharacters(in: .whitespacesAndNewlines))?.host, !host.isEmpty else { return nil }
        return host
    }

    /// What every screen calls it: the listener's name, else the host.
    var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? (host ?? url.trimmingCharacters(in: .whitespacesAndNewlines)) : trimmed
    }

    var isSigned: Bool { !secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    /// An address Koda can call at all: http(s) with a host.
    var hasValidAddress: Bool { Self.isServerAddress(url) }
    /// Switched on and callable: the servers a lookup asks.
    var isUsable: Bool { enabled && hasValidAddress }

    static func isServerAddress(_ text: String) -> Bool {
        guard let c = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = c.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let url = c.url else { return false }
        return MediaNetwork.isCustomSource(url)
    }

    /// The same server written two ways (a trailing slash, a capital host) is one server.
    static func sameAddress(_ a: String, _ b: String) -> Bool {
        let na = normalise(a)
        return !na.isEmpty && na == normalise(b)
    }

    private static func normalise(_ text: String) -> String {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        guard let c = URLComponents(string: trimmed), let scheme = c.scheme?.lowercased(), let host = c.host?.lowercased() else { return trimmed }
        var path = c.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        let port = c.port.map { ":\($0)" } ?? ""
        return "\(scheme)://\(host)\(port)\(path)" + (c.percentEncodedQuery.map { "?\($0)" } ?? "")
    }

    /// Servers out of the stored list. An entry without an id or an address is dropped rather than
    /// guessed at; a repeated id keeps its first.
    static func list(from data: Data?) -> [LosslessServer] {
        guard let data, let raw = try? JSONSerialization.jsonObject(with: data) as? [Any] else { return [] }
        var seen = Set<String>()
        return raw.compactMap { entry in
            guard let item = entry as? [String: Any], let id = item["id"] as? String, !id.isEmpty,
                  let url = item["url"] as? String, !url.isEmpty, seen.insert(id).inserted else { return nil }
            return LosslessServer(id: id, name: item["name"] as? String ?? "", url: url,
                                  secret: item["secret"] as? String ?? "", enabled: item["enabled"] as? Bool ?? true)
        }
    }

    static func data(for list: [LosslessServer]) -> Data {
        let raw: [[String: Any]] = list.map {
            ["id": $0.id, "name": $0.name.trimmingCharacters(in: .whitespacesAndNewlines),
             "url": $0.url.trimmingCharacters(in: .whitespacesAndNewlines),
             "secret": $0.secret.trimmingCharacters(in: .whitespacesAndNewlines), "enabled": $0.enabled]
        }
        return (try? JSONSerialization.data(withJSONObject: raw, options: [.sortedKeys])) ?? Data("[]".utf8)
    }
}

/// How a lookup walks the list. The ids are stored, so they are frozen.
nonisolated enum LosslessLookupOrder: String, CaseIterable, Sendable {
    /// The first server, and the next only when it lacks the song or fails.
    case inOrder = "in_order"
    /// Every server is asked at once and the highest one in the list that has the song plays it.
    case allAtOnce = "all_at_once"

    static func from(_ id: String?) -> LosslessLookupOrder { id.flatMap(Self.init(rawValue:)) ?? .inOrder }
}

/// How hard to ask the server for quality. `apiValue` is the server's own name for the tier.
nonisolated enum LosslessQuality: String, CaseIterable, Sendable {
    /// Up to 24-bit / 192 kHz where the server has it, CD quality otherwise.
    case hiRes = "hi_res"
    /// 16-bit / 44.1 kHz.
    case cd = "cd"

    var apiValue: String { self == .hiRes ? "hi_res_lossless" : "lossless" }
    static func from(_ id: String?) -> LosslessQuality { id.flatMap(Self.init(rawValue:)) ?? .hiRes }
}

/// How much room played lossless songs may take.
nonisolated enum LosslessCacheSize: String, CaseIterable, Sendable {
    case gb1 = "1", gb2 = "2", gb5 = "5", gb10 = "10"
    var bytes: Int64 { (Int64(rawValue) ?? 2) << 30 }
    static func from(_ id: String?) -> LosslessCacheSize { id.flatMap(Self.init(rawValue:)) ?? .gb2 }
}

/// Everything about the listener's lossless servers, read as one snapshot.
nonisolated struct LosslessConfig: Equatable, Sendable {
    var servers: [LosslessServer] = []
    var lookupOrder: LosslessLookupOrder = .inOrder
    /// Play songs from the server instead of YouTube while online.
    var streaming = false
    /// Only on Wi-Fi (an unconstrained, unmetered path): a hi-res stream is 15-35 MB a minute.
    var streamingUnmeteredOnly = true
    var streamingQuality: LosslessQuality = .hiRes
    /// Save songs from the server when downloading.
    var downloads = false
    var downloadQuality: LosslessQuality = .hiRes
    /// A song no server has is saved from YouTube instead of failing.
    var downloadFallback = true
    /// Keep played lossless songs on the device so they are never fetched twice.
    var cacheEnabled = true
    var cacheSize: LosslessCacheSize = .gb2

    /// The servers a lookup asks, top first: switched on, with an address Koda can call.
    var activeServers: [LosslessServer] { servers.filter(\.isUsable) }
    var isConfigured: Bool { !activeServers.isEmpty }
    var primaryServer: LosslessServer? { activeServers.first }
    var streamsLossless: Bool { isConfigured && streaming }
    var offersDownloads: Bool { isConfigured && downloads }

    func server(_ id: String?) -> LosslessServer? { id.flatMap { wanted in servers.first { $0.id == wanted } } }

    /// Changes whenever a server that is asked changes its address or secret, is switched on or
    /// off, added, removed or moved, or the lookup order changes. Whatever was learnt from the
    /// servers belongs to one fingerprint and is forgotten when it changes.
    var fingerprint: String {
        let text = activeServers.map { "\($0.id)\n\($0.url.trimmingCharacters(in: .whitespaces))\n\($0.secret.trimmingCharacters(in: .whitespaces))" }
            .joined(separator: "\u{0}") + "\u{0}\(lookupOrder.rawValue)"
        return SHA256.hash(data: Data(text.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

/// One search result from a lossless server.
nonisolated struct LosslessTrack: Hashable, Sendable {
    var id: String
    var title: String
    var artist: String
    var album: String = ""
    /// Seconds; 0 when the server did not say.
    var durationSec: Int = 0
    var format: String = "flac"
    var quality: String = ""
}

/// Where a lossless track's audio is, once the server has said.
nonisolated enum LosslessSource: Hashable, Sendable {
    /// A DASH manifest (its text alongside). AVPlayer can't play DASH: it is turned into HLS.
    case dash(url: URL, manifest: String)
    /// One file: FLAC, or an MP4 holding FLAC or ALAC.
    case file(url: URL)

    var url: URL {
        switch self {
        case .dash(let url, _), .file(let url): url
        }
    }
}

/// What asking one server about one song came to.
nonisolated enum LosslessAttempt: String, Sendable {
    /// It has the song (and, for a resolution, handed out an address).
    case found
    /// It answered and has no convincing copy.
    case missing
    /// 401/403: the address or the secret is wrong.
    case refused
    /// No connection at all: down, offline, a wrong host, a certificate it cannot prove.
    case unreachable
    /// It took longer than the lookup could wait.
    case timedOut
    /// It answered with something else: a 5xx, a broken answer.
    case failed

    /// The server was there and spoke.
    var answered: Bool { self == .found || self == .missing }
}

nonisolated enum LosslessError: LocalizedError, Sendable {
    /// The server refused the address or the secret.
    case refused(Int)
    /// The server answered but has nothing to play for this song.
    case unavailable(String)
    case http(Int)
    case invalidAddress
    /// The server sent lossy audio where lossless was asked for.
    case lossy(String)
    case malformed(String)

    var errorDescription: String? {
        switch self {
        case .refused(let code): "The lossless server refused access (HTTP \(code))"
        case .unavailable(let why): why
        case .http(let code): "HTTP \(code) from the lossless server"
        case .invalidAddress: "The lossless server address is not a valid URL"
        case .lossy(let entry): "The server sent lossy audio (\(entry))"
        case .malformed(let why): why
        }
    }
}
