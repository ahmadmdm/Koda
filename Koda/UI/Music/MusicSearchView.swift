import SwiftUI
import Speech

struct MusicSearchView: View {
    @Environment(MusicPlayer.self) private var player
    @Environment(LibraryStore.self) private var library
    @Environment(AppState.self) private var app
    @Environment(OfflineStore.self) private var offline
    @Environment(NetworkStatus.self) private var network
    @State private var query = ""
    @State private var search = SearchSession<MusicCard>()
    @FocusState private var searchFocused: Bool
    @State private var filter: MusicSearchFilter = .songs
    @State private var suggestions: [String] = []
    /// Rows YouTube Music offers to open straight away while typing.
    @State private var suggestedResults: [MusicCard] = []
    /// The best match when it is an artist named by the search; otherwise the first song leads.
    @State private var bestArtist: MusicCard?
    @State private var voice = VoiceSearch()

    var body: some View {
        List {
            if search.submitted.isEmpty {
                SearchStart(mode: .music, query: query, suggestions: suggestions,
                            run: submit, fill: { query = $0; searchFocused = true })
                if !suggestedResults.isEmpty {
                    Section("Top results") {
                        ForEach(suggestedResults) { card in resultRow(card) }
                    }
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
                if search.loading {
                    SearchSkeleton(video: false).listRowSeparator(.hidden).listRowBackground(Color.clear)
                }
                if search.saved {
                    Label("Saved results", systemImage: "clock.arrow.circlepath")
                        .font(KodaFont.subheadline).foregroundStyle(.secondary).listRowSeparator(.hidden)
                }
                if let error = search.error {
                    Group {
                        if network.isOnline { ErrorView(message: error) { startSearch() } }
                        else { IllustratedEmptyState(image: AppArt.emptyOffline, title: "No connection", verbatim: error) }
                    }
                    .listRowBackground(Color.clear).listRowSeparator(.hidden)
                }
                if !search.loading, search.error == nil, search.items.isEmpty, bestArtist == nil {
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
                    ForEach(listedResults) { card in resultRow(card) }
                    if let token = search.continuation {
                        pageFooter(token)
                    }
                }
            }
        }
        .listStyle(.plain)
        .m3ListBackground()
        .readableContentWidth()
        .regionalCategoryDestination()
        .navigationTitle("Search")
        .searchable(text: $query, prompt: "Songs, artists, albums")
        .searchFocused($searchFocused)
        .scrollDismissesKeyboard(.immediately)
        // Opening Search with nothing searched yet goes straight to typing.
        .task {
            // After the search field is in the bar; focusing earlier is ignored.
            guard search.submitted.isEmpty, query.isEmpty else { return }
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, query.isEmpty else { return }
            searchFocused = true
        }
        .onSubmit(of: .search) { submit(query) }
        .onChange(of: query) { _, text in
            search.edit(text)
            suggestions = []
            suggestedResults = []
            if search.submitted.isEmpty { bestArtist = nil }
        }
        .task(id: query) {
            guard let q = RecentSearches.cleaned(query), q != search.submitted, network.isOnline else { return }
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, q != search.submitted else { return }
            let found = await suggestionsFor(q)
            guard !Task.isCancelled, q == RecentSearches.cleaned(query), q != search.submitted else { return }
            suggestions = found.queries
            var seen = Set<String>()
            suggestedResults = Array(found.results.filter { seen.insert($0.id).inserted }.prefix(4))
        }
        .task(id: search.id) { await loadResults() }
        .onChange(of: network.isOnline) { _, online in
            if online && (search.saved || search.error != nil) { startSearch() }
        }
        .task(id: search.id) {
            guard filter == .songs, !search.submitted.isEmpty, network.isOnline, bestArtist == nil else { return }
            let id = search.id, q = search.submitted
            let found = await suggestionsFor(q)
            guard !Task.isCancelled, search.id == id else { return }
            bestArtist = MusicAPI.bestArtist(found, query: q)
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
        .onDisappear { voice.cancel() }
        .alert("Voice Search", isPresented: Bindable(voice).unavailable) {
            Button("OK") {}
        } message: {
            Text("Voice search is unavailable. Check microphone and speech recognition access in Settings.")
        }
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

    @ViewBuilder private func resultRow(_ card: MusicCard) -> some View {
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

    private func submit(_ raw: String) {
        guard let q = RecentSearches.cleaned(raw) else { return }
        searchFocused = false
        query = q
        suggestions = []
        suggestedResults = []
        bestArtist = nil
        library.recordSearch(q, mode: .music)
        search.begin(q)
    }

    private func startSearch() {
        guard !search.submitted.isEmpty else { return }
        bestArtist = nil
        search.begin(search.submitted)
    }

    private func loadResults() async {
        let q = search.submitted, f = filter
        let key = "music|\(q)|\(f.rawValue)"
        await search.load(key: key, online: network.isOnline, offline: offline) {
            try await MusicAPI.search(q, filter: f)
        }
    }

    private func pageFooter(_ token: String) -> some View {
        SearchPageFooter(failed: search.pageFailed, online: network.isOnline, retry: search.retryPage) {
            await search.loadMore(token) {
                try await MusicAPI.search(search.submitted, filter: filter, continuation: token)
            }
        }
        .id(token)
    }

    /// Suggestions for a query, kept for the session so submitting a typed query reuses them.
    private func suggestionsFor(_ q: String) async -> MusicSuggestions {
        let key = InnerTube.shared.language + "|" + q
        if !IncognitoMode.isOn, let cached = Self.suggestionCache[key] { return cached }
        let found = await MusicAPI.suggestionsAndResults(q)
        guard !Task.isCancelled, !IncognitoMode.isOn, RecentSearches.isEnabled() else { return found }
        if Self.suggestionCache.count > 100 { Self.suggestionCache.removeAll() }
        if !found.queries.isEmpty || !found.results.isEmpty { Self.suggestionCache[key] = found }
        return found
    }

    @MainActor private static var suggestionCache: [String: MusicSuggestions] = [:]

    /// The card that leads the song results: the artist searched for, else the first song.
    private var bestMatch: MusicCard? {
        guard filter == .songs else { return nil }
        guard !search.loading, search.error == nil else { return nil }
        return bestArtist ?? search.items.first { $0.song != nil }
    }

    private var listedResults: [MusicCard] {
        guard let lead = bestMatch else { return search.items }
        return search.items.filter { $0.id != lead.id }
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
                    .adaptiveGlass(in: .circle, interactive: true)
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
    var unavailable = false
    private var requesting = false
    @ObservationIgnored private let engine = AVAudioEngine()
    @ObservationIgnored private var task: SFSpeechRecognitionTask?
    @ObservationIgnored private var request: SFSpeechAudioBufferRecognitionRequest?
    /// Counts recording sessions, so a late callback or time limit from an earlier one can't stop this one.
    @ObservationIgnored private var recording = 0

    func toggle() {
        if requesting || isRecording { stop(); return }
        requesting = true
        recording += 1
        let id = recording
        SFSpeechRecognizer.requestAuthorization { @Sendable status in
            Task { @MainActor in
                guard self.recording == id else { return }
                guard status == .authorized else { self.requesting = false; self.unavailable = true; return }
                AVAudioApplication.requestRecordPermission { @Sendable granted in
                    Task { @MainActor in
                        guard self.recording == id else { return }
                        self.requesting = false
                        if granted { self.begin() } else { self.unavailable = true }
                    }
                }
            }
        }
    }

    private func begin() {
        guard let recognizer = SFSpeechRecognizer(), recognizer.isAvailable else { unavailable = true; return }
        transcript = ""
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        self.request = request
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .measurement, options: [.duckOthers, .defaultToSpeaker])
            try session.setActive(true)
        } catch {
            unavailable = true
            cleanupAudio()
            return
        }
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            unavailable = true
            cleanupAudio()
            return
        }
        Self.installTap(on: input, format: format, request: request)
        engine.prepare()
        guard (try? engine.start()) != nil else {
            unavailable = true
            cleanupAudio()
            return
        }
        isRecording = true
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

    func cancel() {
        transcript = ""
        stop()
    }

    private func stop() {
        // Also invalidate permission callbacks if Search disappeared during the system prompt.
        recording += 1
        requesting = false
        if isRecording { cleanupAudio() }
    }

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
