import SwiftUI

struct RootView: View {
    @Environment(AppState.self) private var app
    @Environment(MusicPlayer.self) private var player
    @Environment(VideoPlayerModel.self) private var video
    @Environment(ArtworkTint.self) private var artworkTint
    @Environment(NetworkStatus.self) private var network
    @Environment(\.scenePhase) private var scenePhase
    @State private var pendingVideoSearch: String?
    @Namespace private var playerNamespace
    @StoredVideoTheme private var videoTheme
    @Environment(\.m3) private var m3

    var body: some View {
        @Bindable var app = app
        @Bindable var video = video
        Group {
            if app.mode == .video && videoTheme.isClassic && UIDevice.current.userInterfaceIdiom == .phone {
                ClassicShell()
            } else {
                standardTabs
            }
        }
        .fullScreenCover(isPresented: $app.showPlayer) {
            PlayerView()
                .navigationTransition(.zoom(sourceID: "player", in: playerNamespace))
        }
        .fullScreenCover(isPresented: $video.isPresented, onDismiss: {
            guard let query = pendingVideoSearch else { return }
            pendingVideoSearch = nil
            guard video.current == nil, app.mode == .video else { return }
            app.paths[.search] = NavigationPath()
            app.tab = .search
            app.videoSearchRequest = query
        }) {
            WatchView(pendingVideoSearch: $pendingVideoSearch)
                .environment(video)
                // Clear behind the page, so pulling it down shows the app underneath.
                .presentationBackground(.clear)
        }
        .fullScreenCover(item: $app.shorts) { ShortsPagerView(launch: $0) }
        // The full-screen player presents its own copy; this one only shows when nothing covers the root.
        .addToPlaylistPresenter(isActive: !app.showPlayer && !video.isPresented && app.shorts == nil)
        .toastOverlay()
        .background { KeyboardShortcutsLayer() }
        .task(id: player.current?.id) { await artworkTint.update(from: player.current?.artwork) }
        .task {
            player.prepareRestoredSession()
            consumeShare()
            // Smart downloads waits for the first screen and for the network status to arrive.
            try? await Task.sleep(for: .seconds(5))
            SmartDownloads.shared.runIfNeeded()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { consumeShare(); SmartDownloads.shared.runIfNeeded() }
        }
        .onChange(of: network.isWiFi) { _, wifi in
            if wifi { SmartDownloads.shared.runIfNeeded() }
        }
        .modifier(AccountPresenter())
        // Every text without an explicit font uses Thmanyah Sans; explicit KodaFont styles keep
        // their own size and face. Expressive starts from Material's Body Large.
        .font(m3 != nil ? M3Type.bodyLarge.font : KodaFont.body)
    }

    @ViewBuilder private var standardTabs: some View {
        @Bindable var app = app
        TabView(selection: $app.tab) {
            Tab("Home", systemImage: "house.fill", value: AppTab.home) {
                NavigationStack(path: app.path(.home)) {
                    Group {
                        if app.mode == .music { MusicHomeView() } else { VideoHomeView() }
                    }
                    .kodaDestinations()
                }
            }
            if app.mode == .video {
                Tab("Subscriptions", systemImage: "rectangle.stack.badge.play.fill", value: AppTab.subscriptions) {
                    NavigationStack(path: app.path(.subscriptions)) { SubscriptionsView().kodaDestinations() }
                }
            }
            Tab("Library", systemImage: app.mode == .music ? "music.note.square.stack.fill" : "play.square.stack.fill", value: AppTab.library) {
                NavigationStack(path: app.path(.library)) {
                    Group {
                        if app.mode == .music { MusicLibraryView() } else { VideoLibraryView() }
                    }
                    .profileSwitcherToolbar()
                    .kodaDestinations()
                }
            }
            Tab("Settings", systemImage: "gearshape.fill", value: AppTab.settings) {
                NavigationStack(path: app.path(.settings)) { SettingsView().kodaDestinations() }
            }
            Tab(value: AppTab.search, role: .search) {
                NavigationStack(path: app.path(.search)) {
                    Group {
                        if app.mode == .music { MusicSearchView() } else { VideoSearchView() }
                    }
                    .kodaDestinations()
                }
            }
        }
        .tabViewStyle(.sidebarAdaptable)
        .tabBarMinimizeBehavior(.onScrollDown)
        .tabViewBottomAccessory(isEnabled: player.current != nil || video.current != nil) {
            Group {
                if video.current != nil && (app.mode == .video || player.current == nil) {
                    VideoMiniPlayer()
                } else {
                    MiniPlayer()
                        .matchedTransitionSource(id: "player", in: playerNamespace)
                        .onTapGesture { app.showPlayer = true }
                        // Swipe down, or touch and hold › Close Player, to stop the music and hide the bar.
                        .gesture(DragGesture(minimumDistance: 24).onEnded { drag in
                            if drag.translation.height > 40, abs(drag.translation.width) < drag.translation.height {
                                withAnimation(.snappy) { player.stop() }
                            }
                        })
                        .contextMenu {
                            Button("Close Player", systemImage: "xmark.circle", role: .destructive) {
                                withAnimation(.snappy) { player.stop() }
                            }
                        }
                }
            }
        }
    }

    private func consumeShare() {
        if let shared = ShareInbox.take() { app.open(url: shared) }
    }
}
