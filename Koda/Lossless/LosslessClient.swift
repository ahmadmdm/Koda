import CryptoKit
import Foundation

/// Talks to one of the listener's lossless servers (port of upstream `LosslessClient.kt`), the
/// protocol the Android and Windows apps speak:
///
///  - `GET {base}/search?q=..&quality=..&atmos=none` -> `{tracks:[{id,title,artist,album,duration,...}]}`
///  - `GET {base}/stream/{id}?quality=..&atmos=none` -> `{url | streamUrl | directUrl}`, which is a
///    DASH manifest or the file itself.
///
/// `base` is the address the listener typed, `https://host/a/TOKEN`. With a secret, every API call
/// carries `X-LW-TS`, `X-LW-Sign` and `X-LW-Intent`; the signature is HMAC-SHA256 over
/// `"{ts}\n{METHOD}\n{path}\n{token}"` (path without the query, token from the address), hex, lower
/// case. Requests to the media itself are not signed. Nothing here logs an address or a secret.
nonisolated struct LosslessClient: Sendable {
    static let userAgent = "Koda/1.0"
    private static let probeBytes = 2048

    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 20
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config, delegate: MediaNetwork.custom, delegateQueue: nil)
    }()

    let server: LosslessServer
    private let base: String
    private let token: String

    init(server: LosslessServer) {
        self.server = server
        var base = server.url.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        self.base = base
        token = Self.token(in: base)
    }

    /// The access token in an address of the form `.../a/TOKEN/...`; empty when there is none.
    static func token(in address: String) -> String {
        guard let range = address.range(of: "/a/") else { return "" }
        return String(address[range.upperBound...].prefix { $0 != "/" && $0 != "?" && $0 != "#" })
    }

    /// Search, then let `LosslessMatcher` decide. Nil when the server has no convincing copy.
    func find(title: String, artist: String, durationMs: Int, quality: LosslessQuality) async throws -> LosslessTrack? {
        let results = try await search(LosslessMatcher.query(title: title, artist: artist), quality: quality)
        return LosslessMatcher.pick(title: title, artist: artist, durationMs: durationMs, candidates: results)
    }

    func search(_ query: String, quality: LosslessQuality) async throws -> [LosslessTrack] {
        let body = try await api("/search?q=\(Self.encode(query))&quality=\(quality.apiValue)&atmos=none")
        return Self.parseTracks(body)
    }

    /// The address the server hands out for `trackId`, before it is looked at.
    func streamURL(trackId: String, quality: LosslessQuality) async throws -> URL {
        let body = try await api("/stream/\(Self.encode(trackId))?quality=\(quality.apiValue)&atmos=none")
        guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            throw LosslessError.unavailable("Stream answer is not JSON")
        }
        for key in ["url", "streamUrl", "directUrl"] {
            if let text = json[key] as? String, text.hasPrefix("http"), let url = URL(string: text), MediaNetwork.isCustomSource(url) { return url }
        }
        throw LosslessError.unavailable("Stream answer has no address")
    }

    /// What `url` is. The server does not say, so the answer is looked at: a manifest is read whole
    /// (a few kilobytes), a file only as far as its first bytes.
    func source(_ url: URL) async throws -> LosslessSource {
        guard MediaNetwork.isCustomSource(url) else { throw LosslessError.invalidAddress }
        if url.path.lowercased().hasSuffix(".mpd") {
            return .dash(url: url, manifest: try await Self.text(url))
        }
        var request = URLRequest(url: url)
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("bytes=0-\(Self.probeBytes - 1)", forHTTPHeaderField: "Range")
        let (data, response) = try await Self.session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw LosslessError.http((response as? HTTPURLResponse)?.statusCode ?? 0)
        }
        let type = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        let head = String(decoding: data.prefix(Self.probeBytes), as: UTF8.self).drop { $0.isWhitespace }
        if type.contains("dash+xml") || head.hasPrefix("<?xml") || head.hasPrefix("<MPD") {
            return .dash(url: url, manifest: try await Self.text(url))
        }
        return .file(url: url)
    }

    /// A search the server must answer, timed: the connection test. Throws what `api` throws, so a
    /// refusal and an unreachable server read apart.
    func check() async throws -> Int {
        let started = Date()
        _ = try await search("test", quality: .cd)
        return Int(Date().timeIntervalSince(started) * 1000)
    }

    private func api(_ pathAndQuery: String) async throws -> Data {
        guard let url = URL(string: base + pathAndQuery), MediaNetwork.isCustomSource(url),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw LosslessError.invalidAddress
        }
        var request = URLRequest(url: url)
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        let secret = server.secret.trimmingCharacters(in: .whitespacesAndNewlines)
        if !secret.isEmpty {
            let ts = String(Int(Date().timeIntervalSince1970))
            request.setValue(ts, forHTTPHeaderField: "X-LW-TS")
            request.setValue(Self.sign(secret: secret, ts: ts, method: "GET", path: components.percentEncodedPath, token: token),
                             forHTTPHeaderField: "X-LW-Sign")
            request.setValue("stream", forHTTPHeaderField: "X-LW-Intent")
        }
        let (data, response) = try await Self.session.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        switch code {
        case 401, 403: throw LosslessError.refused(code)
        case 404: throw LosslessError.unavailable("Not found on the server")
        case 200..<300: return data
        default: throw LosslessError.http(code)
        }
    }

    static func text(_ url: URL) async throws -> String {
        guard MediaNetwork.isCustomSource(url) else { throw LosslessError.invalidAddress }
        var request = URLRequest(url: url)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw LosslessError.http((response as? HTTPURLResponse)?.statusCode ?? 0)
        }
        return String(decoding: data, as: UTF8.self)
    }

    static func sign(secret: String, ts: String, method: String, path: String, token: String) -> String {
        let key = SymmetricKey(data: Data(secret.utf8))
        let message = Data("\(ts)\n\(method.uppercased())\n\(path)\n\(token)".utf8)
        return HMAC<SHA256>.authenticationCode(for: message, using: key).map { String(format: "%02x", $0) }.joined()
    }

    static func encode(_ text: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._*")
        // Alphanumerics includes non-ASCII letters; encode those too, as a form encoder would.
        return text.unicodeScalars.map { scalar in
            scalar.isASCII && allowed.contains(scalar) ? String(scalar)
                : String(scalar).utf8.map { String(format: "%%%02X", $0) }.joined()
        }.joined()
    }

    /// Tracks out of a search answer. The server writes ids as strings or numbers and the duration in
    /// seconds; anything without an id or a title is skipped rather than guessed at.
    static func parseTracks(_ body: Data) -> [LosslessTrack] {
        guard let root = try? JSONSerialization.jsonObject(with: body) else { return [] }
        let items: [Any]
        if let array = root as? [Any] { items = array }
        else if let object = root as? [String: Any] { items = object["tracks"] as? [Any] ?? object["items"] as? [Any] ?? [] }
        else { return [] }
        return items.compactMap { raw in
            guard let item = raw as? [String: Any] else { return nil }
            let id: String
            switch item["id"] {
            case let s as String where !s.isEmpty: id = s
            case let n as NSNumber: id = n.stringValue
            default: return nil
            }
            guard let title = item["title"] as? String, !title.isEmpty else { return nil }
            func name(_ value: Any?, key: String) -> String {
                if let s = value as? String { return s }
                if let o = value as? [String: Any] { return o[key] as? String ?? "" }
                return ""
            }
            return LosslessTrack(id: id, title: title, artist: name(item["artist"], key: "name"),
                                 album: name(item["album"], key: "title"),
                                 durationSec: max(0, (item["duration"] as? NSNumber)?.intValue ?? 0),
                                 format: item["format"] as? String ?? "flac", quality: item["quality"] as? String ?? "")
        }
    }
}
