import SwiftUI
import WebKit

/// Last-resort playback through YouTube's own embedded player, inside the watch page. The official
/// player runs its verification (visitor identity, cookies, proof of origin) in its own web
/// session, so a video still plays on a connection where every native stream request is refused.
/// It never receives the app's account cookies: the web view has its own store, and a non-persistent
/// one in Incognito.
struct YouTubeInlinePlayer: UIViewRepresentable {
    let videoID: String
    let privateMode: Bool

    nonisolated static func request(id: String, bundleID: String) -> URLRequest? {
        guard let valid = AppState.videoID(id), valid == id, !bundleID.isEmpty,
              let url = URL(string: "https://www.youtube.com/embed/\(valid)?playsinline=1&autoplay=1&enablejsapi=0")
        else { return nil }
        var request = URLRequest(url: url)
        request.setValue("https://\(bundleID.lowercased())/", forHTTPHeaderField: "Referer")
        return request
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.allowsPictureInPictureMediaPlayback = false
        if privateMode { config.websiteDataStore = .nonPersistent() }
        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = context.coordinator
        web.scrollView.isScrollEnabled = false
        web.scrollView.bounces = false
        web.isOpaque = false
        web.backgroundColor = .black
        if let request = Self.request(id: videoID, bundleID: Bundle.main.bundleIdentifier ?? "") {
            web.load(request)
        }
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {}

    static func dismantleUIView(_ web: WKWebView, coordinator: Coordinator) {
        web.pauseAllMediaPlayback()
        web.stopLoading()
        web.navigationDelegate = nil
        web.loadHTMLString("", baseURL: nil)
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        nonisolated static func allows(_ url: URL) -> Bool {
            guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased() else { return false }
            return host == "youtube.com" || host.hasSuffix(".youtube.com") || host == "accounts.google.com"
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let frame = action.targetFrame, let url = action.request.url else { return .cancel }
            if !frame.isMainFrame, ["https", "about"].contains(url.scheme?.lowercased() ?? "") { return .allow }
            return Self.allows(url) ? .allow : .cancel
        }
    }
}
