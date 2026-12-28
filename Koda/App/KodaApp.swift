import SwiftUI
import UIKit

@main
struct KodaApp: App {
    /// Hands Siri's "play … on Koda" requests to `KodaPlayMediaHandler` (Koda/CarPlay/).
    @UIApplicationDelegateAdaptor(KodaAppDelegate.self) private var appDelegate
    @State private var app = AppState()
    @State private var player = MusicPlayer.shared
    @State private var video = VideoPlayerModel.shared
    @State private var library = LibraryStore.shared
    @State private var downloads = DownloadManager.shared
    @State private var artworkTint = ArtworkTint.shared
    @State private var playbackCache = PlaybackCache.shared
    @State private var videoPlaybackCache = VideoPlaybackCache.shared
    @State private var offline = OfflineStore.shared
    @State private var network = NetworkStatus.shared
    init() {
        // Nothing here is needed for the first frame: the Music folder scan and saving MetricKit's
        // reports wait until the UI is up. Koda Cloud, Last.fm and ListenBrainz are switched off
        // (no longer in Settings), so none of them is started.
        // The background tasks' handlers have to be registered before launch ends; asking for the
        // next runs (a call to the scheduler) waits until the UI is up.
        BackgroundRefresh.register()
        BackgroundRefresh.runDebugHookIfAsked()
        Task {
            try? await Task.sleep(for: .seconds(1))
            BackgroundRefresh.scheduleAll()
            await SubscriptionsFeedSnapshot.restore()
            await LocalMusicLibrary.shared.rescan()
        }
        Task.detached(priority: .utility) { Diagnostics.shared.start() }
        // A video split cut off in the last run (A! killed, the phone restarting) left a folder in
        // Documents/Clips that nothing lists or removes.
        Task.detached(priority: .utility) { ClipSplitter.removeUnfinishedSplits(listed: ClipStore.storedFolderNames()) }
        // The background download session has to exist at launch to hear about downloads that ran while Koda was closed.
        _ = VideoDownloadManager.shared
    }

    var body: some Scene {
        // SwiftUI may build a window's content on its own render thread (com.apple.SwiftUI.AsyncRenderer),
        // and WindowGroup's content closure isn't marked for the main actor. Under this target's
        // main-actor default the closure was main-actor isolated, so Swift's isolation check trapped
        // there (crash reports of 25 Nov and 2 Dec). The closure is now @Sendable and only makes a
        // small value; everything that needs the main actor lives in AppScene's body, which SwiftUI
        // always evaluates on the main thread.
        let app = self.app
        WindowGroup(makeContent: { @Sendable in AppSceneRoot(app: app) })
    }

    /// iOS 27 lets AsyncImage use a custom URLSession: give it the artwork session and its 200 MB disk
    /// cache, so any AsyncImage shares the covers `Artwork` has already downloaded.
    struct ArtworkCache: ViewModifier {
        static var session: URLSession { ArtworkLoader.session }

        func body(content: Content) -> some View {
            if #available(iOS 27.0, *) {
                content.asyncImageURLSession(Self.session)
            } else {
                content
            }
        }
    }
}

/// What the window's content closure returns: made from any thread (nonisolated, Sendable), it only
/// carries the app state over to `AppScene`, whose body runs on the main actor.
nonisolated struct AppSceneRoot: View, Sendable {
    let app: AppState

    @MainActor var body: some View { AppScene(app: app) }
}

/// The app's root view with its environment, appearance, tint, links and onboarding.
struct AppScene: View {
    let app: AppState
    @AppStorage("appearance") private var appearance = "system"
    @AppStorage("palette") private var palette = Palette.violet.rawValue
    @AppStorage(VisualStyle.storageKey) private var visualStyle = VisualStyle.standard.rawValue
    @AppStorage(M3Scheme.amoledKey) private var m3Amoled = false
    @AppStorage("onboarded") private var onboarded = false
    @StoredVideoTheme private var videoTheme
    @Environment(\.colorScheme) private var systemScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The artwork's colour, settled after a short quiet period. Kept separate from
    /// `ArtworkTint` so skipping through songs doesn't re-render and re-theme the app per step.
    @State private var artworkSeed: PaletteColor?

    var body: some View {
        let m3 = m3Scheme
        RootView()
            .environment(app)
            .environment(MusicPlayer.shared)
            .environment(VideoPlayerModel.shared)
            .environment(LibraryStore.shared)
            .environment(DownloadManager.shared)
            .environment(ArtworkTint.shared)
            .environment(PlaybackCache.shared)
            .environment(VideoPlaybackCache.shared)
            .environment(OfflineStore.shared)
            .environment(NetworkStatus.shared)
            .environment(AccountModel.shared)
            .environment(CastManager.shared)
            .tint(tint)
            .expressiveRoot(m3)
            .preferredColorScheme(appearance == "light" ? .light : appearance == "dark" ? .dark : nil)
            .onOpenURL { app.open(url: $0) }
            .modifier(KodaApp.ArtworkCache())
            .task(id: palette) { await observeArtworkTint(active: palette == Palette.artwork.rawValue) }
            .sheet(isPresented: Binding(get: { !onboarded }, set: { if !$0 { onboarded = true } })) {
                OnboardingView().environment(LibraryStore.shared).tint(m3?.primary ?? tint).expressiveRoot(m3)
            }
    }

    /// The Material 3 Expressive scheme for the chosen palette and effective light/dark mode, or
    /// nil while the app's own visual style is active. Schemes come from the cache, so an
    /// unrelated scene update doesn't rebuild every tonal role.
    private var m3Scheme: M3Scheme? {
        guard VisualStyle(rawValue: visualStyle) == .expressive else { return nil }
        let dark = appearance == "dark" || (appearance == "system" && systemScheme == .dark)
        let p = Palette(rawValue: palette) ?? .violet
        let seed: (r: Double, g: Double, b: Double)
        if p == .artwork, let s = artworkSeed {
            seed = (s.r, s.g, s.b)
        } else {
            seed = p.seed(dark: dark)
        }
        return M3SchemeCache.shared.scheme(seed: seed, dark: dark, amoled: m3Amoled)
    }

    private var tint: Color {
        if app.mode == .video, app.tab == .home, app.paths[.home]?.isEmpty == true,
           !videoTheme.isClassic, VideoFeedStore.shared.topic == .hype {
            return TrendingStyle.accent
        }
        let p = Palette(rawValue: palette) ?? .violet
        if p == .artwork, let s = artworkSeed { return Color(red: s.r, green: s.g, blue: s.b) }
        return p.color
    }

    /// Tracks the cover colour only while the artwork palette is selected. Changes are coalesced
    /// over 150 ms and applied with a short cross-fade, so a late cover or rapid skipping settles
    /// into one theme update instead of many.
    private func observeArtworkTint(active: Bool) async {
        guard active else { return }
        artworkSeed = Self.currentArtworkSeed()
        while !Task.isCancelled {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                withObservationTracking {
                    _ = ArtworkTint.shared.color
                } onChange: {
                    continuation.resume()
                }
            }
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            let seed = Self.currentArtworkSeed()
            guard seed != artworkSeed else { continue }
            if reduceMotion {
                artworkSeed = seed
            } else {
                withAnimation(.easeInOut(duration: 0.45)) { artworkSeed = seed }
            }
        }
    }

    private static func currentArtworkSeed() -> PaletteColor? {
        guard let color = ArtworkTint.shared.color else { return nil }
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        UIColor(color).getRed(&r, green: &g, blue: &b, alpha: &a)
        return PaletteColor(r: Double(r), g: Double(g), b: Double(b))
    }
}
