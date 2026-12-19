import SwiftUI
import WebKit

/// The official player handles playback and any verification in its own
/// website session. Never copy account cookies into the embedded browser.
struct YouTubeInlinePlayer: UIViewRepresentable {
    let videoID: String
    let page: Bool
    let privateMode: Bool

    static func request(id: String, page: Bool, bundleID: String) -> URLRequest? {
        guard AppState.videoID(id) == id, !bundleID.isEmpty,
              let url = page ? PlaybackVerification.watchURL(id)
                : URL(string: "https://www.youtube.com/embed/\(id)?playsinline=1&autoplay=1&enablejsapi=0")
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
        web.scrollView.isScrollEnabled = page
        web.isOpaque = false
        web.backgroundColor = .black
        if let request = Self.request(id: videoID, page: page, bundleID: Bundle.main.bundleIdentifier ?? "") {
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
        static func allows(_ url: URL) -> Bool {
            guard url.scheme == "https", let host = url.host?.lowercased() else { return false }
            return host == "youtube.com" || host.hasSuffix(".youtube.com") || host == "accounts.google.com"
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let frame = action.targetFrame, let url = action.request.url else { return .cancel }
            if !frame.isMainFrame && ["https", "about"].contains(url.scheme ?? "") { return .allow }
            return Self.allows(url) ? .allow : .cancel
        }
    }
}
