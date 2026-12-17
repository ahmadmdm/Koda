import Foundation

/// Playback and OTA use separate sessions. Never pass a signed playback URL to the updater.
nonisolated enum MediaNetwork {
    private static func host(_ url: URL) -> String? {
        guard url.user == nil, url.password == nil, let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        return host
    }

    static func isYouTube(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.port == nil || url.port == 443,
              let name = host(url) else { return false }
        return name == "googlevideo.com" || name.hasSuffix(".googlevideo.com")
            || name == "youtube.com" || name.hasSuffix(".youtube.com")
    }

    static func streamURL(_ text: String?) -> URL? {
        guard let text, let url = URL(string: text), isYouTube(url) else { return nil }
        return url
    }

    static func isCastResource(_ url: URL) -> Bool {
        isYouTube(url) || (url.scheme == "https" && (url.port == nil || url.port == 443)
            && host(url)?.hasSuffix(".ytimg.com") == true)
    }

    /// Optional user-configured lossless sources can use LAN addresses. Exclude the
    /// installation service even if an old configuration or a DASH entry points there.
    static func isCustomSource(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let raw = host(url), let updater = UpdateChecker.endpoint.host?.lowercased() else { return false }
        let name = raw.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return !name.isEmpty && name != updater && !name.hasSuffix("." + updater)
            && name != "206.168.214.225" && name != "[::ffff:206.168.214.225]"
    }

    static let youtube = MediaRedirects { isYouTube($0) }
    static let cast = MediaRedirects { isCastResource($0) }
    static let api = MediaRedirects { url in
        isYouTube(url) || (url.scheme == "https" && host(url) == "youtubei.googleapis.com")
    }
    static let custom = MediaRedirects { isCustomSource($0) }
    static let session = URLSession(configuration: .ephemeral, delegate: youtube, delegateQueue: nil)
}

nonisolated final class MediaRedirects: NSObject, URLSessionTaskDelegate {
    let allows: @Sendable (URL) -> Bool

    init(_ allows: @escaping @Sendable (URL) -> Bool) {
        self.allows = allows
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(request.url.map(allows) == true ? request : nil)
    }
}
