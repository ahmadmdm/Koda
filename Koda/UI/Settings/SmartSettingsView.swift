import SwiftUI

/// Settings › Smart features: smart downloads, the "don't play" list and resetting what A! learned.
/// `query` is Settings' search text; the section hides when it doesn't match.
struct SmartSection: View {
    var query: String
    @AppStorage(SmartDownloads.enabledKey) private var smartDownloads = false
    @State private var affinity = AffinityStore.shared
    @State private var smart = SmartDownloads.shared
    @State private var confirmReset = false

    private static let keywords = "smart learn skip ai mix downloads offline wifi don't play blocked speed channel ذكي تعلم تخطي تنزيل"
    private static let titles: [String.LocalizationValue] = ["Smart Features", "Smart downloads", "Don't Play List", "Reset What A! Learned"]

    private var matches: Bool {
        guard !query.isEmpty else { return true }
        let text = Self.keywords + " " + Self.titles.map { String(localized: $0) }.joined(separator: " ")
        return text.localizedStandardContains(query) || query.split(separator: " ").allSatisfy { text.localizedStandardContains($0) }
    }

    var body: some View {
        if matches {
            Section {
                Toggle("Smart downloads", isOn: $smartDownloads)
                    .onChange(of: smartDownloads) { _, on in
                        if on { smart.runIfNeeded(force: true) } else { smart.disable() }
                    }
                if smartDownloads {
                    LabeledContent("Kept offline by smart downloads", value: "\(smart.addedIds.count)")
                    if smart.isRunning { Label("Downloading your top songs…", systemImage: "arrow.down.circle") }
                }
                NavigationLink {
                    DontPlayListView()
                } label: {
                    LabeledContent("Don't Play List", value: "\(affinity.data.blocked.count)")
                }
                Button("Reset What A! Learned", role: .destructive) { confirmReset = true }
                    .disabled(affinity.learnedSongCount == 0)
            } header: {
                Text("Smart Features")
            } footer: {
                Text("A! learns on this iPhone from the songs you skip and the ones you play through, and leaves out what you keep skipping from radio and mixes. Smart downloads keeps your 30 most played and liked songs offline, on Wi-Fi only, while charging or when Low Power Mode is off. Videos remember the speed you chose for each channel.")
            }
            .confirmationDialog("Reset what A! learned?", isPresented: $confirmReset, titleVisibility: .visible) {
                Button("Reset", role: .destructive) {
                    affinity.resetLearning()
                    UserDefaults.standard.removeObject(forKey: ChannelSpeeds.defaultsKey)
                }
            } message: {
                Text("Skips, full listens and channel speeds are forgotten. Your history, likes and the Don't Play list stay.")
            }
        }
    }
}

/// The songs the listener asked A! not to play again, with a way to allow each one again.
struct DontPlayListView: View {
    @State private var affinity = AffinityStore.shared

    var body: some View {
        List {
            ForEach(affinity.data.blocked) { song in
                HStack(spacing: 12) {
                    Artwork(url: song.artwork, cornerRadius: 6).frame(width: 44, height: 44)
                    VStack(alignment: .leading) {
                        Text(song.title).lineLimit(1)
                        Text(song.artist).font(KodaFont.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                .swipeActions {
                    Button("Allow Again", systemImage: "arrow.uturn.backward") { affinity.unblock(song.id) }.tint(.green)
                }
            }
        }
        .overlay {
            if affinity.data.blocked.isEmpty {
                EmptyState("No Blocked Songs", systemImage: "hand.thumbsdown",
                                       description: Text("Songs you mark \"Don't Play This Song Again\" appear here. Radio and mixes leave them out."))
            }
        }
        .navigationTitle("Don't Play List")
        .m3ListBackground()
    }
}

/// "Don't play this song again" for a song's menu, or "Allow this song again" once it is blocked.
struct DontPlayAgainButton: View {
    var song: Song
    @Environment(MusicPlayer.self) private var player
    @Environment(AppState.self) private var app

    var body: some View {
        if !song.isLocal {
            if AffinityStore.shared.isBlocked(song.id) {
                Button("Allow This Song Again", systemImage: "arrow.uturn.backward") { AffinityStore.shared.unblock(song.id) }
            } else {
                Button("Don't Play This Song Again", systemImage: "hand.thumbsdown") {
                    player.neverPlayAgain(song)
                    app.showUndoToast("Radio and mixes will leave this song out") {
                        AffinityStore.shared.unblock(song.id)
                    }
                }
            }
        }
    }
}
