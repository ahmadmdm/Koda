import Testing
import SwiftUI
import UIKit
@testable import Koda

/// UI snapshots, written only when the run sets
/// TEST_RUNNER_KODA_SNAPSHOT_DIR (and the covers in TEST_RUNNER_KODA_SNAPSHOT_COVERS); skipped otherwise.
@MainActor
@Suite("Visual snapshots", .serialized)
struct VisualSnapshotTests {
    private var outDir: String? { ProcessInfo.processInfo.environment["KODA_SNAPSHOT_DIR"] }
    private var coversDir: String? { ProcessInfo.processInfo.environment["KODA_SNAPSHOT_COVERS"] }

    private func snapshot(_ view: some View, name: String, dark: Bool, wait: Double = 1.5) async throws {
        guard let outDir, let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.windowLevel = .alert + 10
        window.overrideUserInterfaceStyle = dark ? .dark : .light
        window.rootViewController = UIHostingController(rootView: view)
        window.isHidden = false
        try await Task.sleep(for: .seconds(wait))
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        window.isHidden = true
        try FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
        try image.pngData()?.write(to: URL(fileURLWithPath: outDir).appendingPathComponent(name + ".png"))
    }

    @Test func trendingShowcase() async throws {
        guard outDir != nil else { return }
        let shelves = VideoAPI.parseShelves(try Fixture.json("video_topic_hype_ar"))
        let shelf = try #require(shelves.first)
        let previous = try #require(shelves.last?.videos.first)
        let entry = VideoEntry(video: previous, date: .now, position: 310, duration: 600)
        for large in [false, true] {
            let view = NavigationStack {
                ScrollView {
                    VStack(spacing: 14) {
                        TrendingResume(entry: entry)
                        TrendingShowcase(shelf: shelf)
                    }
                }
                .background { TrendingStyle.Background() }
            }
            .environment(AppState.current ?? AppState())
            .environment(LibraryStore.shared).environment(VideoPlayerModel.shared)
            .environment(\.locale, Locale(identifier: "ar_SA"))
            .environment(\.layoutDirection, .rightToLeft)
            .dynamicTypeSize(large ? .accessibility1 : .large)
            .tint(TrendingStyle.accent)
            try await snapshot(view, name: large ? "bronze-large" : "bronze-dark", dark: !large)
        }
    }

    @Test func playbackSource() async throws {
        guard outDir != nil else { return }
        for dark in [false, true] {
            let view = NavigationStack {
                PlaybackSourceView(mode: dark ? .music : .video, title: "رحلة عبر الجبال",
                    source: .direct(dark ? "rr1---sn-nuj-g0ik.googlevideo.com" : "manifest.googlevideo.com"))
                    .navigationTitle("Playback source").navigationBarTitleDisplayMode(.inline)
            }
            .environment(\.locale, Locale(identifier: "ar_SA"))
            .environment(\.layoutDirection, .rightToLeft)
            try await snapshot(view, name: "source-\(dark ? "dark" : "light")", dark: dark, wait: 0.5)
        }
    }

    @Test func equalizer() async throws {
        guard outDir != nil else { return }
        let suite = "EqualizerSnapshot-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = EqualizerStore(defaults: defaults, target: EqualizerTarget())
        for dark in [false, true] {
            store.select(dark ? .bassBoost : .vocal)
            let view = NavigationStack { EqualizerView(store: store) }
                .environment(\.locale, Locale(identifier: "ar_SA"))
                .environment(\.layoutDirection, .rightToLeft)
            try await snapshot(view, name: "equalizer-\(dark ? "dark" : "light")", dark: dark, wait: 0.6)
        }
        let large = NavigationStack { EqualizerView(store: store) }
            .environment(\.locale, Locale(identifier: "ar_SA"))
            .environment(\.layoutDirection, .rightToLeft)
            .dynamicTypeSize(.accessibility2)
        try await snapshot(large, name: "equalizer-large", dark: false, wait: 0.6)
    }

    @Test func searchStart() async throws {
        guard outDir != nil else { return }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("SearchSnapshot-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = LibraryStore(profiles: ProfileStore(files: ProfileFiles(base: directory)))
        let app = AppState.current ?? AppState()
        for mode in [AppMode.music, .video] {
            let view = NavigationStack {
                List {
                    SearchStart(mode: mode, query: "", suggestions: [], run: { _ in }, fill: { _ in })
                }
                .listStyle(.plain).navigationTitle("Search")
                .regionalCategoryDestination()
                .searchable(text: .constant(""), prompt: "Search")
            }
            .environment(app)
            .environment(library)
            .environment(\.locale, Locale(identifier: "ar_SA"))
            .environment(\.layoutDirection, .rightToLeft)
            try await snapshot(view, name: "search-\(mode.rawValue)", dark: mode == .video, wait: 0.9)
        }
    }

    @Test func player() async throws {
        guard outDir != nil, let coversDir else { return }
        let player = MusicPlayer.shared
        let app = AppState()
        let songs = [
            Song(id: "snapshot-1", title: "ليالي الطرب", artist: "فرقة الشرق", duration: 245, thumbnail: "file://\(coversDir)/cover1.jpg"),
            Song(id: "snapshot-2", title: "نسيم الصباح", artist: "ريم", duration: 3723, thumbnail: "file://\(coversDir)/cover2.jpg"),
        ]
        for (i, song) in songs.enumerated() {
            player.play([song])
            player.pause()
            await ArtworkTint.shared.update(from: song.artwork)
            player.errorMessage = nil
            for dark in [false, true] {
                let view = PlayerView()
                    .environment(app).environment(player).environment(LibraryStore.shared)
                    .environment(ArtworkTint.shared).environment(CastManager.shared)
                    .environment(DownloadManager.shared).environment(PlaybackCache.shared)
                player.errorMessage = nil
                try await snapshot(view, name: "player-song\(i + 1)-\(dark ? "dark" : "light")", dark: dark)
            }
        }
    }

    @Test func onboarding() async throws {
        guard outDir != nil else { return }
        for page in 0...3 {
            try await snapshot(OnboardingView(startPage: page).environment(LibraryStore.shared), name: "onboarding-\(page + 1)-light", dark: false)
        }
        try await snapshot(OnboardingView(startPage: 2).environment(LibraryStore.shared), name: "onboarding-3-dark", dark: true)
    }

    @Test func iconPicker() async throws {
        guard outDir != nil else { return }
        for dark in [false, true] {
            let view = NavigationStack {
                Form { Section("Appearance") { AppIconPicker() } }.navigationTitle("Settings")
            }
            try await snapshot(view, name: "icon-picker-\(dark ? "dark" : "light")", dark: dark)
        }
    }
}
