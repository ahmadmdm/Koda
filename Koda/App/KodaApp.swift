import SwiftUI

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
    @AppStorage("onboarded") private var onboarded = false
    @StoredVideoTheme private var videoTheme

    var body: some View {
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
            .preferredColorScheme(appearance == "light" ? .light : appearance == "dark" ? .dark : nil)
            .onOpenURL { app.open(url: $0) }
            .modifier(KodaApp.ArtworkCache())
            .sheet(isPresented: Binding(get: { !onboarded }, set: { if !$0 { onboarded = true } })) {
                OnboardingView().environment(LibraryStore.shared).tint(tint)
            }
    }

    private var tint: Color {
        if app.mode == .video, app.tab == .home, app.paths[.home]?.isEmpty == true,
           !videoTheme.isClassic, VideoFeedStore.shared.topic == .hype {
            return TrendingStyle.accent
        }
        let p = Palette(rawValue: palette) ?? .violet
        if p == .artwork, let c = ArtworkTint.shared.color { return c }
        return p.color
    }
}
