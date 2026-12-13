import SwiftUI
import Speech

struct MusicSearchView: View {
    @Environment(MusicPlayer.self) private var player
    @Environment(LibraryStore.self) private var library
    @Environment(AppState.self) private var app
    @Environment(OfflineStore.self) private var offline
    @Environment(NetworkStatus.self) private var network
    @State private var query = ""
    @State private var submitted = ""
    @FocusState private var searchFocused: Bool
    @State private var filter: MusicSearchFilter = .songs
    @State private var results: [MusicCard] = []
    @State private var continuation: String?
    @State private var suggestions: [String] = []
    /// Rows YouTube Music offers to open straight away while typing.
    @State private var suggestedResults: [MusicCard] = []
    /// The best match when it is an artist named by the search; otherwise the first song leads.
    @State private var bestArtist: MusicCard?
    @State private var loading = false
    @State private var error: String?
    @State private var voice = VoiceSearch()
    @State private var searchTask: Task<Void, Never>?

    var body: some View {
        List {
            if submitted.isEmpty {
                if !suggestions.isEmpty || !suggestedResults.isEmpty {
                    Section {
                        ForEach(suggestions, id: \.self) { s in
                            Button { submit(s) } label: { Label(s, systemImage: "magnifyingglass").foregroundStyle(.primary) }
                        }
                    }
                    if !suggestedResults.isEmpty {
                        Section("Top results") {
                            ForEach(Array(suggestedResults.enumerated()), id: \.element.id) { i, card in
                                resultRow(card, index: i)
                            }
                        }
                    }
                } else if !library.data.musicSearches.isEmpty {
                    Section {
                        ForEach(library.data.musicSearches, id: \.self) { s in
                            Button { submit(s) } label: { Label(s, systemImage: "clock.arrow.circlepath").foregroundStyle(.primary) }
                        }
                        .onDelete { library.data.musicSearches.remove(atOffsets: $0) }
                    } header: {
                        HStack { Text("Recent"); Spacer(); Button("Clear") { library.data.musicSearches.removeAll() }.font(KodaFont.caption) }
                    }
                } else {
                    ContentUnavailableView("Search YouTube Music", systemImage: "music.magnifyingglass",
                                           description: Text("Songs, albums, artists, playlists and videos."))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
            } else {
                Section {
                    // Scrolling chips rather than a segmented picker, so longer labels (Arabic) never truncate.
                    ScrollView(.horizontal, showsIndicators: false) {
                        GlassEffectContainer(spacing: 8) {
                            HStack(spacing: 8) {
                                ForEach(MusicSearchFilter.allCases) { f in
                                    Button { filter = f } label: { Text(f.title).font(KodaFont.sans(15, .medium, .subheadline)) }
                                        .filterChip(selected: filter == f)
                                }
                            }
                            .padding(.horizontal, 16)
                        }
                    }
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: Spacing.xxs, leading: 0, bottom: Spacing.xxs, trailing: 0))
                }
                if loading && results.isEmpty { LoadingView().listRowBackground(Color.clear).listRowSeparator(.hidden) }
                if let error, results.isEmpty {
                    Group {
                        if network.isOnline { ErrorView(message: error) { startSearch() } }
                        else { IllustratedEmptyState(image: AppArt.emptyOffline, title: "No connection", verbatim: error) }
                    }
                    .listRowBackground(Color.clear).listRowSeparator(.hidden)
                }
                if !loading, error == nil, results.isEmpty, bestArtist == nil {
                    IllustratedEmptyState(image: AppArt.emptySearch, title: "No results", message: "Try other words or check the spelling.")
                        .listRowBackground(Color.clear).listRowSeparator(.hidden)
                }
                if let lead = bestMatch {
                    Section {
                        BestMatchCard(card: lead) { if let song = lead.song { player.play([song], radio: true) } }
                            .listRowSeparator(.hidden)
                    } header: { Text("Best match") }
                }
                Section {
                    ForEach(Array(listedResults.enumerated()), id: \.element.id) { i, card in
                        resultRow(card, index: i)
                    }
                    if let continuation {
                        ProgressView().frame(maxWidth: .infinity).task(id: continuation) { await loadMore() }
                    }
                }
            }
        }
        .listStyle(.plain)
        .readableContentWidth()
        .navigationTitle("Search")
        .searchable(text: $query, prompt: "Songs, artists, albums")
        .searchFocused($searchFocused)
        .scrollDismissesKeyboard(.immediately)
        // Opening Search with nothing searched yet goes straight to typing.
        .task {
            // After the search field is in the bar; focusing earlier is ignored.
            guard submitted.isEmpty, query.isEmpty else { return }
            try? await Task.sleep(for: .milliseconds(350))
            searchFocused = true
        }
        .onSubmit(of: .search) { submit(query) }
        .onChange(of: query) { _, new in
            if new.isEmpty { searchTask?.cancel(); submitted = ""; results = []; bestArtist = nil; continuation = nil; error = nil; loading = false }
        }
        // Restarts (cancelling the previous one) on every keystroke, so a slow answer for an older
        // prefix can never replace the suggestions for what is typed now.
        .task(id: query) {
            let q = query
            guard !q.isEmpty, q != submitted, network.isOnline else { suggestions = []; suggestedResults = []; return }
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            let found = await suggestionsFor(q)
            guard !Task.isCancelled, q == query, q != submitted else { return }
            suggestions = found.queries
            suggestedResults = Array(found.results.prefix(4))
        }
        .onChange(of: filter) { startSearch() }
        // ⌘F from a hardware keyboard.
        .onChange(of: app.focusSearch) { searchFocused = true }
        .onChange(of: app.searchRequest, initial: true) { _, request in
            guard let request else { return }
            app.searchRequest = nil
            submit(request)
        }
        .onChange(of: voice.transcript) { _, t in if !t.isEmpty { query = t } }
        .onChange(of: voice.isRecording) { _, rec in if !rec, !voice.transcript.isEmpty { submit(voice.transcript) } }
        // Leaving Search mid-sentence turns the microphone off instead of leaving it on for the time limit.
        .onDisappear { if voice.isRecording { voice.stop() } }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { voice.toggle() } label: {
                    Image(systemName: voice.isRecording ? "mic.fill" : "mic").symbolEffect(.pulse, isActive: voice.isRecording)
                }
                .accessibilityLabel(voice.isRecording ? "Stop Voice Search" : "Voice Search")
            }
            ToolbarItem(placement: .principal) { ModeSwitcher() }
        }
    }

    @ViewBuilder private func resultRow(_ card: MusicCard, index: Int) -> some View {
        if let song = card.song {
            SongRow(song: song, subtitle: card.subtitle) {
                player.play([song], radio: true)
            }
        } else if let route = card.route {
            NavigationLink(value: route) {
                HStack(spacing: 12) {
                    Artwork(url: card.artwork, cornerRadius: card.kind == .artist ? 25 : Radius.small,
                            placeholderIcon: card.kind == .artist ? "person.fill" : "square.stack")
                        .frame(width: 50, height: 50)
                    VStack(alignment: .leading) {
                        Text(card.title).lineLimit(1)
                        Text(card.subtitle).font(KodaFont.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
        }
    }

    private func submit(_ q: String) {
        let q = q.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        searchFocused = false
        query = q
        submitted = q
        suggestions = []
        suggestedResults = []
        if !IncognitoMode.isOn { library.addSearch(q, mode: .music) }
        startSearch()
    }

    /// One search at a time: a newer query or filter cancels the one in flight, so its late
    /// answer can't replace the newer results.
    private func startSearch() {
        searchTask?.cancel()
        // At once, so "No results" never shows for a moment before the search begins.
        if !submitted.isEmpty { loading = true }
        searchTask = Task { await search() }
    }

    private func search() async {
        guard !submitted.isEmpty else { return }
        let q = submitted, f = filter
        loading = true; error = nil
        // The previous query's next page must not be appended to this one's results.
        continuation = nil
        defer { if !Task.isCancelled { loading = false } }
        let key = "music|\(q)|\(f.rawValue)"
        bestArtist = nil
        if f == .songs, network.isOnline {
            // Usually answered from what typing the query already fetched.
            Task {
                let found = await suggestionsFor(q)
                guard q == submitted, f == filter else { return }
                bestArtist = MusicAPI.bestArtist(found, query: q)
            }
        }
        guard network.isOnline else {
            if let saved = offline.search([MusicCard].self, key: key) {
                results = saved; continuation = nil; error = nil
            } else {
                self.error = String(localized: "No connection. Search results you have opened before appear here.")
                results = []
            }
            return
        }
        do {
            let (items, next) = try await MusicAPI.search(q, filter: f)
            guard !Task.isCancelled, q == submitted, f == filter else { return }
            results = items; continuation = next
            offline.saveSearch(items, key: key)
        } catch {
            guard !Task.isCancelled, q == submitted, f == filter else { return }
            if let saved = offline.search([MusicCard].self, key: key) {
                results = saved; self.error = nil
            } else {
                self.error = error.localizedDescription; results = []
            }
        }
    }

    /// Suggestions for a query, kept for the session so submitting a typed query reuses them.
    private func suggestionsFor(_ q: String) async -> MusicSuggestions {
        if let cached = Self.suggestionCache[q] { return cached }
        let found = await MusicAPI.suggestionsAndResults(q)
        if Self.suggestionCache.count > 100 { Self.suggestionCache.removeAll() }
        if !found.queries.isEmpty || !found.results.isEmpty { Self.suggestionCache[q] = found }
        return found
    }

    @MainActor private static var suggestionCache: [String: MusicSuggestions] = [:]

    /// The card that leads the song results: the artist searched for, else the first song.
    private var bestMatch: MusicCard? {
        guard filter == .songs else { return nil }
        return bestArtist ?? results.first { $0.song != nil }
    }

    private var listedResults: [MusicCard] {
        guard let lead = bestMatch, bestArtist == nil else { return results }
        return results.filter { $0.id != lead.id }
    }

    private func loadMore() async {
        guard network.isOnline, let token = continuation else { return }
        let q = submitted, f = filter
        let page = try? await MusicAPI.search(q, filter: f, continuation: token)
        // A new search started meanwhile: this page belongs to the old results.
        guard !Task.isCancelled, continuation == token, q == submitted, f == filter else { return }
        if let (items, next) = page {
            let ids = Set(results.map(\.id))
            let fresh = items.filter { !ids.contains($0.id) }
            results += fresh
            // A page that adds nothing new would only bring the same spinner back.
            continuation = fresh.isEmpty ? nil : next
        } else { continuation = nil }
    }
}

/// The best match at the top of the results: a song with a large cover and a play button, or the
/// artist the search named, with a round photo.
struct BestMatchCard: View {
    var card: MusicCard
    var play: () -> Void
    @Environment(MusicPlayer.self) private var player

    var body: some View {
        if let route = card.route, card.song == nil {
            NavigationLink(value: route) { content }
        } else {
            Button(action: play) { content }
                .buttonStyle(.plain)
                .contextMenu { if let song = card.song { SongMenuItems(song: song) } }
        }
    }

    private var content: some View {
        HStack(spacing: 16) {
            Artwork(url: card.artwork, cornerRadius: card.kind == .artist ? 48 : Radius.medium,
                    placeholderIcon: card.kind == .artist ? "person.fill" : "music.note")
                .frame(width: 96, height: 96)
            VStack(alignment: .leading, spacing: 4) {
                Text(card.title).font(KodaFont.title3).lineLimit(2)
                Text(card.kind == .artist ? String(localized: "Artist") : card.subtitle)
                    .font(KodaFont.subheadline).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer(minLength: 0)
            if card.song != nil {
                Image(systemName: player.currentId == card.id && player.isPlaying ? "waveform" : "play.fill")
                    .font(KodaFont.title3)
                    .frame(width: 48, height: 48)
                    .glassEffect(.regular.interactive(), in: .circle)
                    .accessibilityLabel("Play")
            }
        }
        .padding(.vertical, Spacing.xs)
        .contentShape(Rectangle())
    }
}

/// On-device speech recognition for voice search.
@MainActor
@Observable
final class VoiceSearch {
    var transcript = ""
    var isRecording = false
    @ObservationIgnored private let engine = AVAudioEngine()
    @ObservationIgnored private var task: SFSpeechRecognitionTask?
    @ObservationIgnored private var request: SFSpeechAudioBufferRecognitionRequest?
    /// Counts recording sessions, so a late callback or time limit from an earlier one can't stop this one.
    @ObservationIgnored private var recording = 0

    func toggle() { isRecording ? stop() : start() }

    func start() {
        SFSpeechRecognizer.requestAuthorization { @Sendable status in
            Task { @MainActor in
                guard status == .authorized else { return }
                AVAudioApplication.requestRecordPermission { @Sendable granted in
                    Task { @MainActor in if granted { self.begin() } }
                }
            }
        }
    }

    private func begin() {
        guard let recognizer = SFSpeechRecognizer(), recognizer.isAvailable else { return }
        transcript = ""
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        self.request = request
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .measurement, options: [.duckOthers, .defaultToSpeaker])
            try session.setActive(true)
        } catch {
            cleanupAudio()
            return
        }
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0 else {
            cleanupAudio()
            return
        }
        input.removeTap(onBus: 0)
        Self.installTap(on: input, format: format, request: request)
        engine.prepare()
        guard (try? engine.start()) != nil else {
            cleanupAudio()
            return
        }
        isRecording = true
        recording += 1
        let id = recording
        task = recognizer.recognitionTask(with: request) { @Sendable result, error in
            let text = result?.bestTranscription.formattedString
            let final = result?.isFinal ?? false
            Task { @MainActor in
                guard id == self.recording else { return }
                if let text { self.transcript = text }
                if final || error != nil { self.stop() }
            }
        }
        Task { try? await Task.sleep(for: .seconds(6)); if self.isRecording, id == self.recording { self.stop() } }
    }

    /// The tap runs on the audio render thread, so it is built outside the main actor.
    nonisolated private static func installTap(on input: AVAudioInputNode, format: AVAudioFormat, request: SFSpeechAudioBufferRecognitionRequest) {
        input.removeTap(onBus: 0)
        let sink = BufferSink(request: request)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { @Sendable buffer, _ in sink.append(buffer) }
    }

    /// Hands tap buffers to the recognition request from the audio thread. Speech documents
    /// `append(_:)` as callable from any thread; the request is not marked Sendable, so the
    /// guarantee is stated here once instead of importing the whole module as `@preconcurrency`.
    nonisolated private final class BufferSink: @unchecked Sendable {
        private let request: SFSpeechAudioBufferRecognitionRequest
        init(request: SFSpeechAudioBufferRecognitionRequest) { self.request = request }
        func append(_ buffer: AVAudioPCMBuffer) { request.append(buffer) }
    }

    func stop() { cleanupAudio() }

    /// Stops the engine and gives the audio session back, including after a failed start: otherwise
    /// the microphone indicator stays on, playback stays ducked and no later tap can undo it.
    private func cleanupAudio() {
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        task?.cancel()
        task = nil
        request = nil
        isRecording = false
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, policy: .longFormAudio)
        // Deactivating would stop the app's own music or video that was playing underneath the search.
        if !MusicPlayer.shared.isPlaying, !VideoPlayerModel.shared.isPlaying {
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
        }
    }
}
