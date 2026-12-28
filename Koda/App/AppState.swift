import AppIntents
import SwiftUI
import Observation

enum AppTab: Hashable { case home, library, subscriptions, settings, search }

@MainActor
@Observable
final class AppState {
    var mode: AppMode = AppMode(rawValue: UserDefaults.standard.string(forKey: "appMode") ?? "music") ?? .music {
        didSet {
            UserDefaults.standard.set(mode.rawValue, forKey: "appMode")
            // Music mode has no Subscriptions tab.
            if mode == .music && tab == .subscriptions { tab = .home }
        }
    }
    var tab: AppTab = .home
    var paths: [AppTab: NavigationPath] = [.home: NavigationPath(), .library: NavigationPath(), .subscriptions: NavigationPath(), .settings: NavigationPath(), .search: NavigationPath()]
    var showPlayer = false
    var addToPlaylist: [Song]?
    /// The song whose links the share sheet shows (`SongShareSheet`).
    var shareSong: Song?
    /// A downloaded song waiting for the listener to confirm removing its download.
    var confirmDeleteDownload: Song?
    /// Bumped by ⌘F, so the search tab puts the cursor in its field.
    var focusSearch = 0
    var shorts: ShortsLaunch?
    var toast: String?
    /// An action shown beside the toast (Undo after hiding or blocking), run and cleared on tap.
    struct UndoAction {
        var label: String
        var run: @MainActor () -> Void
    }
    var toastUndo: UndoAction?
    @ObservationIgnored private var toastGeneration = 0
    /// A search asked for from outside the view, for example by Siri; the search tab runs it.
    var searchRequest: String?
    var videoSearchRequest: String?

    /// The app's state, for App Intents running in the app's process.
    private(set) static weak var current: AppState?

    init() {
        Self.current = self
        KodaShortcuts.updateAppShortcutParameters()
    }

    func path(_ tab: AppTab) -> Binding<NavigationPath> {
        Binding(get: { self.paths[tab] ?? NavigationPath() }, set: { self.paths[tab] = $0 })
    }

    func navigate(_ route: Route) {
        showPlayer = false
        shorts = nil
        VideoPlayerModel.shared.isPresented = false
        if tab == .settings || (tab == .subscriptions && mode == .music) { tab = .home }
        paths[tab, default: NavigationPath()].append(route)
    }

    func search(_ text: String) {
        showPlayer = false
        VideoPlayerModel.shared.isPresented = false
        mode = .music
        tab = .search
        paths[.search] = NavigationPath()
        searchRequest = text
    }

    func showToast(_ key: String.LocalizationValue) {
        let text = String(localized: key)
        // Longer messages (errors) stay long enough to read.
        presentToast(text, undo: nil, seconds: text.count > 40 ? 4 : 2)
    }

    /// A toast with an Undo button that takes the action back when tapped, and stays long enough
    /// to reach it. The local change has already happened; Undo reverses it.
    func showUndoToast(_ key: String.LocalizationValue, undo: @escaping @MainActor () -> Void) {
        presentToast(String(localized: key), undo: UndoAction(label: String(localized: "Undo"), run: undo), seconds: 5)
    }

    func dismissToast() {
        toastGeneration += 1
        toast = nil
        toastUndo = nil
    }

    private func presentToast(_ text: String, undo: UndoAction?, seconds: Double) {
        toastGeneration += 1
        let generation = toastGeneration
        toast = text
        toastUndo = undo
        Task {
            try? await Task.sleep(for: .seconds(seconds))
            guard toastGeneration == generation else { return }
            toast = nil
            toastUndo = nil
        }
    }

    /// Closes the Shorts pager and the watch page; true when either was showing.
    @discardableResult
    func closeVideoCovers() -> Bool {
        let wasShowing = shorts != nil || VideoPlayerModel.shared.isPresented
        shorts = nil
        VideoPlayerModel.shared.isPresented = false
        return wasShowing
    }

    /// Runs `present` once a full-screen cover that is being dismissed has gone, so the next one
    /// is not presented behind it.
    func afterCoverDismissal(_ wasShowing: Bool, _ present: @escaping @MainActor () -> Void) {
        guard wasShowing else { present(); return }
        Task { try? await Task.sleep(for: .milliseconds(500)); present() }
    }

    /// Opens shared YouTube / YouTube Music links (watch, youtu.be, shorts, playlist, channel).
    func open(url: URL) {
        if url.scheme == "koda", url.host == "nowplaying" {
            if MusicPlayer.shared.current != nil {
                mode = .music
                afterCoverDismissal(closeVideoCovers()) { self.showPlayer = true }
            }
            return
        }
        // A link handed over by the Share Extension; the extension may also have opened the app.
        if url.scheme == "koda", url.host == "share" {
            if let shared = ShareInbox.take() { open(url: shared) }
            return
        }
        // The download Live Activity: the downloaded videos, in video mode.
        if url.scheme == "koda", url.host == "downloads" {
            mode = .video
            let wasShowing = closeVideoCovers() || showPlayer
            showPlayer = false
            afterCoverDismissal(wasShowing) {
                // From the tab's root, so tapping the activity again doesn't stack another copy.
                if self.tab == .settings { self.tab = .home }
                self.paths[self.tab] = NavigationPath()
                self.navigate(.videoDownloads)
            }
            return
        }
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let query = Dictionary((comps?.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
        let host = url.host ?? ""
        var parts = url.pathComponents.filter { $0 != "/" }
        // koda://shorts/ID and koda://channel/ID carry the first path part in the host. A wrapped web link
        // (koda://youtu.be/ID, koda://www.youtube.com/shorts/ID) keeps its site as the host: inserting that
        // made "youtu.be" the video id, which played an unrelated clip YouTube serves under that name.
        if url.scheme == "koda", !host.isEmpty, !Self.isYouTubeHost(host) { parts.insert(host, at: 0) }
        let isMusic = host.contains("music.youtube.com")
        // With Shorts hidden, a Shorts link falls through to the watch page below.
        if parts.first == "shorts", !isMusic, !HideShorts.isOn, let id = parts.dropFirst().first {
            // Dismiss what is showing first: a second full-screen cover presented in the same
            // update as the first one's dismissal never appears.
            let wasShowing = closeVideoCovers() || showPlayer
            showPlayer = false
            afterCoverDismissal(wasShowing) { self.shorts = ShortsLaunch(items: [ShortItem(id: id)]) }
            return
        }
        let candidate = query["v"] ?? (host.contains("youtu.be") ? parts.first : nil)
            ?? (["shorts", "live", "embed", "v"].contains(parts.first ?? "") ? parts.dropFirst().first : nil)
        if let v = candidate.flatMap(Self.videoID) {
            if isMusic || mode == .music {
                let wasShowing = closeVideoCovers()
                Task {
                    let info = try? await InnerTube.shared.player(videoId: v)
                    // YouTube's auto-generated artist channels are named "Artist - Topic"; show just the artist.
                    let author = (info?.author ?? "").replacingOccurrences(of: " - Topic", with: "", options: [.anchored, .backwards])
                    let song = Song(id: v, title: info?.title ?? String(localized: "Song"), artist: author,
                                    duration: info.map { Int($0.duration) }, thumbnail: info?.thumbnail)
                    MusicPlayer.shared.play([song], radio: true)
                    afterCoverDismissal(wasShowing) { self.showPlayer = true }
                }
            } else {
                let wasShowing = shorts != nil || showPlayer
                shorts = nil
                showPlayer = false
                afterCoverDismissal(wasShowing) { VideoPlayerModel.shared.open(Video(id: v, title: "", channel: "")) }
            }
        } else if let list = query["list"] {
            if isMusic { mode = .music; navigate(.playlist(list)) } else { navigate(.videoPlaylist(list, String(localized: "Playlist"))) }
        } else if parts.first == "channel", let id = parts.dropFirst().first {
            if isMusic { navigate(.artist(id)) } else { mode = .video; navigate(.channel(id)) }
        } else if parts.first == "browse", let id = parts.dropFirst().first {
            navigate(id.hasPrefix("MPRE") ? .album(id) : .artist(id))
        }
    }

    /// youtube.com, m./www./music.youtube.com, youtu.be and youtube-nocookie.com.
    nonisolated static func isYouTubeHost(_ host: String) -> Bool {
        let h = host.lowercased()
        return h == "youtu.be" || h.hasSuffix(".youtu.be") || h == "youtube.com" || h.hasSuffix(".youtube.com")
            || h == "youtube-nocookie.com" || h.hasSuffix(".youtube-nocookie.com")
    }

    /// A YouTube video id is 11 characters of [A-Za-z0-9_-]; anything else (a host name, a share
    /// tracking suffix) is not one. Trailing junk after the id (some apps append it) is cut off.
    nonisolated static func videoID(_ raw: String) -> String? {
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-")
        let id = String(raw.prefix(while: { allowed.contains($0) }))
        return id.count == 11 ? id : nil
    }
}

enum Palette: String, CaseIterable, Identifiable {
    case violet, emerald, sunset, ocean, crimson, blossom, solar, midnight, artwork
    var id: String { rawValue }
    var title: String { self == .artwork ? String(localized: "From Artwork") : String(localized: String.LocalizationValue(rawValue.capitalized)) }
    /// The accent in light and dark: the dark-mode copy is lighter, so tinted text, glyphs and the selected
    /// tab keep at least 4.5:1 against a black background; the light copy of the paler palettes is deeper,
    /// for the same contrast against white.
    var color: Color {
        switch self {
        case .violet, .artwork: Self.dynamic(light: (0.40, 0.31, 0.64), dark: (0.58, 0.48, 0.90))
        case .emerald: Color(red: 0.11, green: 0.55, blue: 0.36)
        case .sunset: Self.dynamic(light: (0.82, 0.36, 0.15), dark: (0.93, 0.45, 0.24))
        case .ocean: Self.dynamic(light: (0.12, 0.47, 0.80), dark: (0.24, 0.56, 0.92))
        case .crimson: Self.dynamic(light: (0.78, 0.16, 0.23), dark: (0.90, 0.26, 0.32))
        case .blossom: Self.dynamic(light: (0.80, 0.27, 0.52), dark: (0.89, 0.38, 0.62))
        case .solar: Self.dynamic(light: (0.66, 0.47, 0.0), dark: (0.86, 0.65, 0.10))
        case .midnight: Self.dynamic(light: (0.25, 0.27, 0.55), dark: (0.48, 0.52, 0.92))
        }
    }

    /// The accent as concrete RGB for the light or dark scheme, for deriving the Material 3
    /// Expressive tonal palette (the same pairs as `color`, which stays dynamic).
    nonisolated func seed(dark: Bool) -> (r: Double, g: Double, b: Double) {
        switch self {
        case .violet, .artwork: dark ? (0.58, 0.48, 0.90) : (0.40, 0.31, 0.64)
        case .emerald: (0.11, 0.55, 0.36)
        case .sunset: dark ? (0.93, 0.45, 0.24) : (0.82, 0.36, 0.15)
        case .ocean: dark ? (0.24, 0.56, 0.92) : (0.12, 0.47, 0.80)
        case .crimson: dark ? (0.90, 0.26, 0.32) : (0.78, 0.16, 0.23)
        case .blossom: dark ? (0.89, 0.38, 0.62) : (0.80, 0.27, 0.52)
        case .solar: dark ? (0.86, 0.65, 0.10) : (0.66, 0.47, 0.0)
        case .midnight: dark ? (0.48, 0.52, 0.92) : (0.25, 0.27, 0.55)
        }
    }

    /// UIKit and SwiftUI resolve dynamic colours on whatever thread is rendering, not only the main one:
    /// a main-actor closure here trapped with an isolation assertion (seen opening the music player).
    nonisolated private static func dynamic(light: (CGFloat, CGFloat, CGFloat), dark: (CGFloat, CGFloat, CGFloat)) -> Color {
        Color(UIColor { @Sendable traits in
            let c = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: c.0, green: c.1, blue: c.2, alpha: 1)
        })
    }
}

enum PlayerStyle: String, CaseIterable, Identifiable {
    case classic, hero, editorial, canvas, bento, dial, gesture, sticker, morph, custom
    var id: String { rawValue }
    var title: String { String(localized: String.LocalizationValue(rawValue.capitalized)) }
    var icon: String {
        switch self {
        case .classic: "rectangle.portrait"
        case .hero: "photo.fill"
        case .editorial: "textformat.size.larger"
        case .canvas: "paintpalette.fill"
        case .bento: "square.grid.2x2.fill"
        case .dial: "dial.medium.fill"
        case .gesture: "hand.draw.fill"
        case .sticker: "seal.fill"
        case .morph: "seal"
        case .custom: "square.on.square.dashed"
        }
    }
}
